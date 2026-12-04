#!/usr/bin/env bash
# A kód mesterséges intelligencia segítségével készült. Ezt az egyetemi szabályzatnak megfelelően itt jelölöm. [AI1]
#
# aes67-laptop.sh - a laptop (PipeWire AES67 teszt-ado + ptp4l grandmaster) osszes
# beallitasa egyetlen fajlban; barmikor teljesen visszaallithato.
#
#   ./aes67-laptop.sh install [-i IFACE] [--p2p]   telepites / frissites (ujrafuttathato)
#   ./aes67-laptop.sh uninstall                    gyari allapot: minden altala telepitett elem torlese
#   ./aes67-laptop.sh status                       mi van telepitve, mi fut
#   --dry-run (install/uninstall mellett)          semmit nem modosit, csak kiirja, mit tenne
#
# Normal felhasznalokent futtasd (nem sudo-val); a rendszerszintu lepesekhez sudo jelszot ker.
#
# Amit az install letrehoz, es az uninstall torol:
#   ~/.config/pipewire/pipewire.conf.d/50-aes67.conf  PipeWire: SAP + RTP ado + PTP0-Driver (TAI ora)
#   /etc/linuxptp/aes67-gm.cfg                        ptp4l grandmaster (AES67 media profile)
#   /etc/systemd/system/ptp4l-aes67@.service          ptp4l szolgaltatas; ExecStartPre: kernel TAI = 37
#   /etc/NetworkManager/dispatcher.d/90-aes67         az adapter felallasakor: ptp4l indul, PipeWire
#                                                     ujraindul (a SAP-modulnak IP-cim kell indulaskor);
#                                                     MAC alapjan, igy az USB-port csereje sem gond
#   /usr/local/sbin/aes67-laptop                      e szkript masolata (a fentiek hivjak)
#   NetworkManager profil "aes67-lan"                 csak ha az adapterhez meg nincs profil
#   alapertelmezett hangkimenet: aes67-sink           (WirePlumber-allapot)
#   kernel TAI-UTC kulonbseg: 37 s                    csak memoriaban; az uninstall 0-ra allitja
# A regi kezi telepites maradekait is torli: /usr/local/bin/tai_offset,
# ~/.config/pipewire/pipewire.conf.d/aes67-sender.conf.bak, a ptp4l-aes67@ engedelyezesei.
#
# A kernel TAI-offset csak a CLOCK_TAI-t hasznalo programokat erinti (PipeWire clock.id = "tai");
# a rendszerora (UTC), az ido kijelzese, a fajlidok, az NTP es a bongeszok valtozatlanok.

set -euo pipefail

ADAPTER_MAC="${AES67_MAC:-00:e0:4c:68:0f:01}"   # az AES67 LAN USB-adaptere
INSTALLED=/usr/local/sbin/aes67-laptop
UNIT=/etc/systemd/system/ptp4l-aes67@.service
GMCFG=/etc/linuxptp/aes67-gm.cfg
DISPATCH=/etc/NetworkManager/dispatcher.d/90-aes67
OLD_TAI=/usr/local/bin/tai_offset
NM_PROFILE=aes67-lan
PW_DIR="$HOME/.config/pipewire/pipewire.conf.d"
PW_CONF="$PW_DIR/50-aes67.conf"
PW_OLD="$PW_DIR/aes67-sender.conf.bak"
WP_STATE="$HOME/.local/state/wireplumber"

DRY=""          # --dry-run: a fajlok ide kerulnek, a parancsokat csak kiirjuk
DRYROOT=""

say()  { printf '%s\n' "$*"; }
warn() { printf 'FIGYELEM: %s\n' "$*" >&2; }
die()  { printf 'HIBA: %s\n' "$*" >&2; exit 1; }

# ---- vegrehajtas (dry-run tamogatassal) ----

as_root() {                         # parancs rootkent
    if [ -n "$DRY" ]; then say "  [sudo] $*"; else sudo "$@"; fi
}
as_user() {                         # parancs a felhasznalo neveben, ami a rendszert modositja
    if [ -n "$DRY" ]; then say "  [user] $*"; else "$@"; fi
}
put_root_file() {                   # put_root_file <ut> <mod>  (tartalom a stdin-en)
    if [ -n "$DRY" ]; then
        mkdir -p "$DRYROOT$(dirname "$1")"; cat > "$DRYROOT$1"; say "  [sudo] iras: $1 ($2)"
    else
        sudo mkdir -p "$(dirname "$1")"; sudo tee "$1" > /dev/null; sudo chmod "$2" "$1"
    fi
}
put_user_file() {                   # put_user_file <ut>
    if [ -n "$DRY" ]; then
        mkdir -p "$DRYROOT$(dirname "$1")"; cat > "$DRYROOT$1"; say "  [user] iras: $1"
    else
        mkdir -p "$(dirname "$1")"; cat > "$1"
    fi
}
rm_root() { for f; do if [ -n "$DRY" ]; then say "  [sudo] torles: $f"; else sudo rm -f "$f"; fi; done; }
rm_user() { for f; do if [ -e "$f" ] || [ -L "$f" ]; then as_user rm -f "$f"; fi; done; }

# ---- segedek ----

iface_by_mac() {                    # az adapter jelenlegi neve
    local d
    for d in /sys/class/net/*; do
        if [ "$(cat "$d/address" 2>/dev/null)" = "${ADAPTER_MAC,,}" ]; then basename "$d"; return 0; fi
    done
    return 1
}

gmid_of() {                         # ptp4l clockIdentity a MAC-bol: AA-BB-CC-FF-FE-DD-EE-FF
    local m; m=$(cat "/sys/class/net/$1/address")
    m=${m^^}
    IFS=: read -r a b c d e f <<< "$m"
    printf '%s-%s-%s-FF-FE-%s-%s-%s' "$a" "$b" "$c" "$d" "$e" "$f"
}

nm_profiles_for_mac() {             # az adapterhez kotott NetworkManager-profilok neve
    command -v nmcli > /dev/null || return 0
    local name type mac
    while IFS=: read -r name type; do
        [ "$type" = "802-3-ethernet" ] || continue
        mac=$(nmcli -g 802-3-ethernet.mac-address con show "$name" 2>/dev/null | tr -d '\\')
        if [ "${mac,,}" = "${ADAPTER_MAC,,}" ]; then printf '%s\n' "$name"; fi
    done < <(nmcli -t -f NAME,TYPE con show 2>/dev/null)
}

# kernel TAI-UTC kulonbseg lekerdezese / beallitasa (adjtimex, ADJ_TAI); rootkent allit
tai() {
    python3 - "$@" <<'EOF'
import ctypes, ctypes.util, os, sys
class TV(ctypes.Structure):
    _fields_ = [("s", ctypes.c_long), ("us", ctypes.c_long)]
class TX(ctypes.Structure):          # struct timex (linux/timex.h)
    _fields_ = [("modes", ctypes.c_uint), ("offset", ctypes.c_long), ("freq", ctypes.c_long),
                ("maxerror", ctypes.c_long), ("esterror", ctypes.c_long), ("status", ctypes.c_int),
                ("constant", ctypes.c_long), ("precision", ctypes.c_long), ("tolerance", ctypes.c_long),
                ("time", TV), ("tick", ctypes.c_long), ("ppsfreq", ctypes.c_long),
                ("jitter", ctypes.c_long), ("shift", ctypes.c_int), ("stabil", ctypes.c_long),
                ("jitcnt", ctypes.c_long), ("calcnt", ctypes.c_long), ("errcnt", ctypes.c_long),
                ("stbcnt", ctypes.c_long), ("tai", ctypes.c_int), ("pad", ctypes.c_int * 11)]
libc = ctypes.CDLL(ctypes.util.find_library("c"), use_errno=True)
tx = TX()
if len(sys.argv) > 1:
    tx.modes, tx.constant = 0x0080, int(sys.argv[1])      # ADJ_TAI
if libc.adjtimex(ctypes.byref(tx)) < 0:
    sys.exit("adjtimex: " + os.strerror(ctypes.get_errno()))
now = TX(); libc.adjtimex(ctypes.byref(now)); print(now.tai)
EOF
}

# ---- a telepitett tartalom ----

gen_pipewire() {                    # gen_pipewire <iface> <gmid>
    cat <<EOF
# aes67-laptop.sh altal telepitve (uninstall torli). PipeWire AES67 teszt-ado:
# L24, 48 kHz, 2 csatorna, 1 ms packet time, PTP-hez kotve.

context.objects = [
    # Graf-meghajto a TAI orarol (AES67 5.). NE legyen benne "object.export = true":
    # attol ket PTP0-Driver jon letre.
    { factory = spa-node-factory
        args = {
            factory.name    = support.node.driver
            node.name       = PTP0-Driver
            node.group      = pipewire.ptp0
            priority.driver = 100000
            clock.name      = "clock.system.ptp0"
            clock.id        = "tai"
            resync.ms       = 1.5
        }
    }
]

context.modules = [
    # SAP bejelentes (AES67 9., E.2)
    { name = libpipewire-module-rtp-sap
        args = {
            local.ifname = "$1"
            sap.ip       = "239.255.255.255"
            sap.port     = 9875
            net.ttl      = 32
            net.loop     = false
            stream.rules = [
                { matches = [ { sess.sap.announce = true } ]
                  actions = { announce-stream = { } } }
            ]
        }
    }

    { name = libpipewire-module-rtp-sink
        args = {
            local.ifname      = "$1"
            destination.ip    = "239.69.0.1"        # 6.1.3: 239.0.0.0/8
            destination.port  = 5004                # 6.3
            net.mtu           = 1280
            net.ttl           = 32
            net.loop          = false
            net.dscp          = 34                  # 6.2: AF41
            sess.min-ptime    = 1                   # 7.2.1: 1 ms (48 minta)
            sess.max-ptime    = 1
            rtp.ptime         = 1
            sess.name         = "Laptop AES67"
            sess.media        = "audio"
            sess.latency.msec = 3
            # 8.3: az RTP-idobelyeg = PTP0-Driver ora, eltolas nelkul. Itt ES a stream.props-ban
            # is kell, kulonben a PipeWire veletlen eltolassal kuld (mediaclk:direct=0 mellett).
            sess.ts-direct    = true
            sess.ts-offset    = 0
            sess.ts-refclk    = "ptp=IEEE1588-2008:$2:0"   # 8.2
            audio.format      = "S24BE"             # L24 (7.1)
            audio.rate        = 48000
            audio.channels    = 2
            audio.position    = [ FL FR ]
            stream.props = {
                node.name           = "aes67-sink"
                node.description    = "AES67 (Laptop)"
                media.class         = "Audio/Sink"
                device.api          = "aes67"
                node.virtual        = false
                node.always-process = true
                node.group          = "pipewire.ptp0"
                sess.sap.announce   = true
                rtp.ntp             = 0
                sess.ts-direct       = true
                sess.ts-offset       = 0
                rtp.sender-ts-offset = 0
            }
        }
    }
]
EOF
}

gen_gmcfg() {                       # gen_gmcfg <E2E|P2P>
    cat <<EOF
# aes67-laptop.sh altal telepitve (uninstall torli).
# ptp4l: a laptop mint PTP grandmaster, AES67 media profile (A melleklet).
# Szoftveres idobelyegzessel a ptp4l a rendszerorat (UTC) osztja, ARB idoskalan.

[global]
domainNumber            0
# priority1 < 128: ez a gep nyeri a BTCA-t
priority1               100
priority2               128
clockClass              248
# A.2.2 alapertekek
logAnnounceInterval     1
logSyncInterval         -3
logMinDelayReqInterval  0
logMinPdelayReqInterval 0
announceReceiptTimeout  3
# A.1, A.2.3: UDP/IPv4; E2E (alapeset) vagy P2P - a vevokkel egyezzen
network_transport       UDPv4
delay_mechanism         $1
# 6.2: DSCP EF
dscp_event              46
dscp_general            46
utc_offset              37
time_stamping           software
# USB-s halozati kartyanal lassan jon a TX idobelyeg
tx_timestamp_timeout    50
EOF
}

gen_unit() {                        # gen_unit <ptp4l utvonal>
    cat <<EOF
# aes67-laptop.sh altal telepitve (uninstall torli).
# PTP grandmaster (AES67) a(z) %i interfeszen; a NetworkManager-dispatcher inditja, amikor
# az adapter felall, es az interfesszel egyutt all le.

[Unit]
Description=PTP grandmaster (AES67), %i
BindsTo=sys-subsystem-net-devices-%i.device
After=sys-subsystem-net-devices-%i.device

[Service]
ExecStartPre=$INSTALLED tai 37
ExecStart=$1 -f $GMCFG -i %i -m -q
Restart=always
RestartSec=3
EOF
}

gen_dispatch() {                    # gen_dispatch <felhasznalo>
    cat <<EOF
#!/bin/sh
# aes67-laptop.sh altal telepitve (uninstall torli).
exec $INSTALLED nm-dispatch "\$1" "\$2" "$ADAPTER_MAC" "$1"
EOF
}

# A NetworkManager hivja rootkent: ha az AES67 adapter felallt, ptp4l indul, a PipeWire
# konfigban az interfesznev frissul (USB-port csere), es a felhasznalo PipeWire-je ujraindul.
nm_dispatch() {
    local ifc=$1 action=$2 mac=$3 user=$4 home conf
    [ "$action" = "up" ] || exit 0
    [ "$(cat "/sys/class/net/$ifc/address" 2>/dev/null)" = "${mac,,}" ] || exit 0
    systemctl start "ptp4l-aes67@$ifc.service" || true
    home=$(getent passwd "$user" | cut -d: -f6)
    conf="$home/.config/pipewire/pipewire.conf.d/50-aes67.conf"
    if [ -f "$conf" ] && ! grep -q "local.ifname *= *\"$ifc\"" "$conf"; then
        sed -i "s/local.ifname *= *\"[^\"]*\"/local.ifname = \"$ifc\"/" "$conf"
        chown "$user:" "$conf"
    fi
    systemctl --user -M "$user@" restart pipewire pipewire-pulse wireplumber 2>/dev/null || true
}

# ---- parancsok ----

restart_pipewire() {
    as_user systemctl --user restart pipewire pipewire-pulse wireplumber
}

other_ptp4l() {                     # a szolgaltatason kivul futo ptp4l folyamatok
    local p
    for p in $(pgrep -x ptp4l 2>/dev/null); do
        systemctl status "$p" 2>/dev/null | grep -q 'ptp4l-aes67@' || ps -o pid=,args= -p "$p"
    done
}

disable_old_instances() {           # korabbi "systemctl enable ptp4l-aes67@..." linkjei
    local l
    for l in /etc/systemd/system/*.wants/ptp4l-aes67@*.service; do
        [ -e "$l" ] || [ -L "$l" ] || continue
        rm_root "$l"
    done
}

cmd_install() {
    local ifc="" mode=E2E
    while [ $# -gt 0 ]; do
        case $1 in
            -i) ifc=$2; shift 2 ;;
            --p2p) mode=P2P; shift ;;
            *) die "ismeretlen kapcsolo: $1" ;;
        esac
    done
    [ -n "$ifc" ] || ifc=$(iface_by_mac) || die "az adapter ($ADAPTER_MAC) nincs bedugva; add meg: -i <interfesz>"
    [ -e "/sys/class/net/$ifc" ] || die "nincs ilyen interfesz: $ifc"
    local ptp4l; ptp4l=$(command -v ptp4l) || die "a ptp4l nincs telepitve (Arch: pacman -S linuxptp)"
    command -v python3 > /dev/null || die "python3 kell (a kernel TAI-offset beallitasahoz)"
    local others; others=$(other_ptp4l)
    if [ -n "$others" ]; then
        msg="kezzel inditott ptp4l fut, allitsd le elobb (Ctrl+C):"$'\n'"$others"
        if [ -n "$DRY" ]; then warn "$msg"; else die "$msg"; fi
    fi
    local gmid; gmid=$(gmid_of "$ifc")

    say "Telepites: interfesz $ifc, grandmaster $gmid, kesleltetesmeres $mode"
    [ -n "$DRY" ] || sudo -v
    as_root install -m755 "$(readlink -f "$0")" "$INSTALLED"
    gen_gmcfg "$mode" | put_root_file "$GMCFG" 644
    gen_unit "$ptp4l" | put_root_file "$UNIT" 644
    gen_dispatch "$(id -un)" | put_root_file "$DISPATCH" 755
    disable_old_instances
    rm_root "$OLD_TAI"
    as_root systemctl daemon-reload
    as_root systemctl restart "ptp4l-aes67@$ifc.service"

    if [ -z "$(nm_profiles_for_mac)" ]; then
        say "NetworkManager-profil letrehozasa: $NM_PROFILE (DHCP, nem alapertelmezett utvonal)"
        as_user nmcli con add type ethernet con-name "$NM_PROFILE" ethernet.mac-address "$ADAPTER_MAC" \
            ipv4.method auto ipv4.never-default yes ipv6.method disabled connection.autoconnect yes
    fi

    gen_pipewire "$ifc" "$gmid" | put_user_file "$PW_CONF"
    rm_user "$PW_OLD"
    restart_pipewire
    if [ -z "$DRY" ]; then
        local i
        for i in $(seq 20); do pactl list short sinks 2>/dev/null | grep -q aes67-sink && break; sleep 0.5; done
    fi
    as_user pactl set-default-sink aes67-sink || warn "az aes67-sink nem jelent meg (status, journalctl --user -u pipewire)"
    say "Kesz. Visszaallitas: $0 uninstall"
}

cmd_uninstall() {
    say "Visszaallitas gyari allapotra"
    [ -n "$DRY" ] || sudo -v
    as_root systemctl stop 'ptp4l-aes67@*.service' || true
    disable_old_instances
    if [ -n "$DRY" ]; then say "  [sudo] kernel TAI-offset: 0"
    else tai_root 0; fi
    rm_root "$UNIT" "$GMCFG" "$DISPATCH" "$INSTALLED" "$OLD_TAI"
    as_root rmdir --ignore-fail-on-non-empty /etc/linuxptp 2>/dev/null || true
    as_root systemctl daemon-reload
    as_root systemctl reset-failed 'ptp4l-aes67@*.service' 2>/dev/null || true

    if nmcli -g NAME con show 2>/dev/null | grep -qx "$NM_PROFILE"; then
        as_user nmcli con delete "$NM_PROFILE"
    fi
    local p
    for p in $(nm_profiles_for_mac); do
        [ "$p" = "$NM_PROFILE" ] || say "Megjegyzes: a(z) \"$p\" NetworkManager-profilt nem ez a szkript hozta letre, megmarad (torles: nmcli con delete \"$p\")"
    done

    rm_user "$PW_CONF" "$PW_OLD"
    if [ -d "$PW_DIR" ]; then as_user rmdir --ignore-fail-on-non-empty "$PW_DIR" "$(dirname "$PW_DIR")"; fi
    # WirePlumber: az aes67-sinkre vonatkozo megjegyzett beallitasok (alapertelmezes, celok)
    as_user systemctl --user stop wireplumber || true
    local f
    for f in "$WP_STATE/default-nodes" "$WP_STATE/stream-properties"; do
        if [ -f "$f" ] && grep -q aes67 "$f"; then as_user sed -i '/aes67/d' "$f"; fi
    done
    restart_pipewire
    say "Kesz: minden AES67-beallitas torolve."
}

tai_root() {                        # a kernel TAI-offset beallitasa rootkent, e fajl tai fuggvenyevel
    sudo bash -c "$(declare -f tai); tai $1" > /dev/null
}

show() { printf '  %-52s %s\n' "$1" "$2"; }
exists() { if [ -e "$1" ]; then echo "VAN"; else echo "-"; fi; }

cmd_status() {
    local ifc; ifc=$(iface_by_mac) || ifc=""
    say "Adapter ($ADAPTER_MAC): ${ifc:-nincs bedugva}"
    show "$PW_CONF" "$(exists "$PW_CONF")"
    show "$PW_OLD (regi)" "$(exists "$PW_OLD")"
    show "$GMCFG" "$(exists "$GMCFG")"
    if [ -e "$GMCFG" ]; then show "  kesleltetesmeres" "$(awk '$1=="delay_mechanism"{print $2}' "$GMCFG")"; fi
    show "$UNIT" "$(exists "$UNIT")"
    show "$DISPATCH" "$(exists "$DISPATCH")"
    show "$INSTALLED" "$(exists "$INSTALLED")"
    show "$OLD_TAI (regi)" "$(exists "$OLD_TAI")"
    local l
    for l in /etc/systemd/system/*.wants/ptp4l-aes67@*.service; do
        if [ -L "$l" ]; then show "regi engedelyezes" "$l"; fi
    done
    local u
    for u in $(systemctl list-units --plain --no-legend 'ptp4l-aes67@*' 2>/dev/null | awk '{print $1}'); do
        show "$u" "$(systemctl is-active "$u")"
    done
    local others; others=$(other_ptp4l)
    [ -z "$others" ] || show "szolgaltatason kivuli ptp4l" "$others"
    show "kernel TAI-offset" "$(tai) s"
    show "NetworkManager-profil(ok) az adapterhez" "$(nm_profiles_for_mac | paste -sd, -)"
    show "alapertelmezett hangkimenet" "$(pactl get-default-sink 2>/dev/null || echo ?)"
}

case ${1:-} in
    install|uninstall)
        cmd=$1; shift
        args=()
        for a; do
            if [ "$a" = "--dry-run" ]; then DRY=1; else args+=("$a"); fi
        done
        [ "$(id -u)" -ne 0 ] || die "normal felhasznalokent futtasd (a sudo-t a szkript kezeli)"
        if [ -n "$DRY" ]; then DRYROOT=$(mktemp -d); say "(proba: fajlok ide: $DRYROOT)"; fi
        "cmd_$cmd" "${args[@]}"
        ;;
    status)      cmd_status ;;
    tai)         shift; tai "$@" ;;
    nm-dispatch) shift; nm_dispatch "$@" ;;
    *)           sed -n '4,13p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
