#!/usr/bin/env bash
# A kód mesterséges intelligencia segítségével készült. Ezt az egyetemi szabályzatnak megfelelően itt jelölöm. [AI1]
#
# aes67-laptop.sh - AES67 teszt-ado (PipeWire) + PTP grandmaster (ptp4l) egy Linux laptopon.
# Minden beallitas ebbol az egy fajlbol jon, es barmikor teljesen visszaallithato.
#
#   ./aes67-laptop.sh deps                      fuggosegek ellenorzese, telepito parancs kiirasa
#   ./aes67-laptop.sh install [kapcsolok]       telepites / frissites (ujrafuttathato)
#       -i IFACE        az AES67 halozat interfesze (alap: az egyetlen vezetekes, IP-vel)
#       --p2p           peer-to-peer kesleltetesmeres (alap: E2E; a vevokkel egyezzen)
#       --ip CIDR       statikus cim az uj NetworkManager-profilhoz, pl. 192.168.88.2/24
#   ./aes67-laptop.sh uninstall                 gyari allapot: minden altala telepitett elem torlese
#   ./aes67-laptop.sh status                    mi van telepitve, mi fut
#   --dry-run (install/uninstall mellett)       semmit nem modosit, csak kiirja, mit tenne
#
# Normal felhasznalokent futtasd (nem sudo-val); a rendszerszintu lepesekhez sudo jelszot ker.
#
# FUGGOSEGEK (a szkript nem telepit csomagot; a "deps" parancs ellenoriz es kiirja a parancsot)
#   kotelezo:  bash >= 4, systemd, sudo, coreutils/util-linux, grep, sed, awk
#              linuxptp (ptp4l)
#              PipeWire >= 1.0 mint hangszerver (a RTP/SAP modulokkal), WirePlumber
#   ajanlott:  pactl (az alapertelmezett hangkimenet beallitasahoz)
#              NetworkManager (az adapter be-/kihuzasanak kovetese; nelkule a szolgaltatas az
#              interfeszhez kotve indul, a PipeWire-t pedig az IP-cim utan kezzel kell ujrainditani)
#   csomagok:
#     Debian 13+, Ubuntu 24.04+, Mint 22+:  sudo apt install linuxptp pipewire pipewire-pulse
#                                           wireplumber libpipewire-0.3-modules pulseaudio-utils
#     Fedora 39+:                           sudo dnf install linuxptp pipewire pipewire-pulseaudio
#                                           wireplumber pulseaudio-utils
#     openSUSE Tumbleweed / Leap 16:        sudo zypper install linuxptp pipewire pipewire-pulseaudio
#                                           wireplumber pulseaudio-utils
#     Arch, Manjaro, EndeavourOS:           sudo pacman -S linuxptp pipewire pipewire-pulse
#                                           wireplumber libpulse
#   (Ubuntu 22.04 / Debian 12 PipeWire-je tul regi az AES67 modulokhoz.)
#
# AMIT AZ INSTALL LETREHOZ (es az uninstall torol):
#   ~/.config/pipewire/pipewire.conf.d/50-aes67.conf   PipeWire: SAP + RTP ado + PTP0-Driver
#   /etc/linuxptp/aes67-gm.cfg                         ptp4l grandmaster (AES67 media profile)
#   /etc/systemd/system/ptp4l-aes67@.service           ptp4l szolgaltatas
#   /etc/NetworkManager/dispatcher.d/90-aes67          az adapter felallasakor (MAC alapjan, igy
#                                                      USB-port csere utan is): ptp4l indul, a PipeWire
#                                                      ujraindul (a SAP-modulnak IP-cim kell)
#   /var/lib/aes67-laptop/state                        mit kell az uninstallnak visszacsinalnia
#   ha szukseges: NetworkManager-profil "aes67-lan", tuzfal-szabaly (UDP 319-320, firewalld/ufw),
#   a NetworkManager-dispatcher engedelyezese; az alapertelmezett hangkimenet: aes67-sink.
#
# IDO: szoftveres idobelyegzessel a ptp4l a rendszerorat (UTC) osztja, ezert a PipeWire is a
# rendszerorat hasznalja (clock.id = "realtime"): az RTP-idobelyeg igy pontosan a halozati PTP-ido.
# A szkript a rendszerorahoz, az NTP-hez es a kernel idobeallitasaihoz nem nyul.

set -euo pipefail

STATE_DIR=/var/lib/aes67-laptop
STATE="$STATE_DIR/state"
UNIT=/etc/systemd/system/ptp4l-aes67@.service
GMDIR=/etc/linuxptp
GMCFG="$GMDIR/aes67-gm.cfg"
NM_DISPATCH_DIR=/etc/NetworkManager/dispatcher.d
DISPATCH="$NM_DISPATCH_DIR/90-aes67"
NM_PROFILE=aes67-lan
LEGACY=(/usr/local/sbin/aes67-laptop /usr/local/bin/tai_offset)   # korabbi valtozatok maradekai

DRY=""          # --dry-run: a fajlok ide kerulnek, a parancsokat csak kiirjuk
DRYROOT=""

say()  { printf '%s\n' "$*"; }
warn() { printf 'FIGYELEM: %s\n' "$*" >&2; }
die()  { printf 'HIBA: %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" > /dev/null 2>&1; }

# A felhasznalo utvonalai (csak felhasznaloi parancsokban; systemd/NM alatt nincs HOME).
user_paths() {
    : "${HOME:?a HOME nincs beallitva}"
    CFG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
    PW_DIR="$CFG_HOME/pipewire/pipewire.conf.d"
    PW_CONF="$PW_DIR/50-aes67.conf"
    PW_OLD="$PW_DIR/aes67-sender.conf.bak"
    WP_STATE="${XDG_STATE_HOME:-$HOME/.local/state}/wireplumber"
}

# ---- vegrehajtas (dry-run tamogatassal) ----

as_root() { if [ -n "$DRY" ]; then say "  [sudo] $*"; else sudo "$@"; fi; }
as_user() { if [ -n "$DRY" ]; then say "  [user] $*"; else "$@"; fi; }
put_root_file() {                   # put_root_file <ut> <mod>  (tartalom a stdin-en)
    if [ -n "$DRY" ]; then
        mkdir -p "$DRYROOT$(dirname "$1")"; cat > "$DRYROOT$1"; say "  [sudo] iras: $1 ($2)"
    else
        sudo mkdir -p "$(dirname "$1")"; sudo tee "$1" > /dev/null; sudo chmod "$2" "$1"
        if have restorecon; then sudo restorecon -F "$1" 2> /dev/null || true; fi   # SELinux
    fi
}
put_user_file() {
    if [ -n "$DRY" ]; then
        mkdir -p "$DRYROOT$(dirname "$1")"; cat > "$DRYROOT$1"; say "  [user] iras: $1"
    else
        mkdir -p "$(dirname "$1")"; cat > "$1"
    fi
}
rm_root() { local f; for f; do if [ -e "$f" ] || [ -L "$f" ]; then as_root rm -f "$f"; fi; done; }
rm_user() { local f; for f; do if [ -e "$f" ] || [ -L "$f" ]; then as_user rm -f "$f"; fi; done; }

state_get() {                       # state_get <kulcs>: a korabbi telepites feljegyzese
    if [ -r "$STATE" ]; then sed -n "s/^$1=//p" "$STATE" | tail -1; fi
}

# ---- felderites ----

find_ptp4l() {                      # Debian/Fedora: /usr/sbin, ami nincs a felhasznalo PATH-jan
    local p
    for p in "$(command -v ptp4l 2> /dev/null || true)" /usr/sbin/ptp4l /usr/bin/ptp4l /sbin/ptp4l; do
        if [ -n "$p" ] && [ -x "$p" ]; then printf '%s\n' "$p"; return 0; fi
    done
    return 1
}

is_wired() {                        # fizikai Ethernet: van eszkoze, nem wifi/hid/kotes, tipus 1
    local d=/sys/class/net/$1
    [ -e "$d/device" ] && [ ! -e "$d/wireless" ] && [ ! -e "$d/phy80211" ] && [ ! -e "$d/bridge" ] &&
        [ ! -e "$d/bonding" ] && [ "$(cat "$d/type" 2> /dev/null)" = 1 ]
}

pick_iface() {                      # az egyetlen vezetekes interfesz IPv4-cimmel
    local d n found=()
    for d in /sys/class/net/*; do
        n=$(basename "$d")
        if is_wired "$n" && ip -4 -o addr show dev "$n" 2> /dev/null | grep -q inet; then found+=("$n"); fi
    done
    [ "${#found[@]}" -eq 1 ] || return 1
    printf '%s\n' "${found[0]}"
}

iface_by_mac() {
    local d
    for d in /sys/class/net/*; do
        if [ "$(cat "$d/address" 2> /dev/null)" = "$1" ]; then basename "$d"; return 0; fi
    done
    return 1
}

gmid_of() {                         # ptp4l clockIdentity a MAC-bol: AA-BB-CC-FF-FE-DD-EE-FF
    local m a b c d e f
    m=$(cat "/sys/class/net/$1/address"); m=${m^^}
    IFS=: read -r a b c d e f <<< "$m"
    printf '%s-%s-%s-FF-FE-%s-%s-%s' "$a" "$b" "$c" "$d" "$e" "$f"
}

owned_by_pkg() {                    # egy utvonal valamelyik csomag resze-e
    if have dpkg && dpkg -S "$1" > /dev/null 2>&1; then return 0; fi
    if have rpm && rpm -qf "$1" > /dev/null 2>&1; then return 0; fi
    if have pacman && pacman -Qo "$1" > /dev/null 2>&1; then return 0; fi
    return 1
}

gmdir_ours() {                      # az /etc/linuxptp-t mi hoztuk letre (nincs, vagy csak a mienk van benne)
    [ -d "$GMDIR" ] || return 0
    [ -z "$(find "$GMDIR" -mindepth 1 ! -name "$(basename "$GMCFG")" -print -quit 2> /dev/null)" ] &&
        ! owned_by_pkg "$GMDIR"
}

nm_running() { have nmcli && nmcli -t -f RUNNING general 2> /dev/null | grep -q running; }

nm_profiles_for() {                 # nm_profiles_for <mac> <iface>: az adapterhez kotott profilok
    nm_running || return 0
    local name type mac ifn
    while IFS=: read -r name type; do
        [ "$type" = "802-3-ethernet" ] || continue
        mac=$(nmcli -g 802-3-ethernet.mac-address con show "$name" 2> /dev/null | tr -d '\\')
        ifn=$(nmcli -g connection.interface-name con show "$name" 2> /dev/null)
        if [ "${mac,,}" = "$1" ] || [ "$ifn" = "$2" ]; then printf '%s\n' "$name"; fi
    done < <(nmcli -t -f NAME,TYPE con show 2> /dev/null)
}

pw_version() { pipewire --version 2> /dev/null | sed -n 's/.*[Ll]inked with libpipewire \([0-9.]*\).*/\1/p' | tail -1; }
ver_ge() { printf '%s\n%s\n' "$2" "$1" | sort -V -C; }      # $1 >= $2

pw_module() {                       # a PipeWire RTP modulja (Debian: multiarch konyvtar)
    ls /usr/lib*/pipewire-0.3/libpipewire-module-rtp-sink.so \
       /usr/lib/*/pipewire-0.3/libpipewire-module-rtp-sink.so 2> /dev/null | head -1
}

distro_cmd() {                      # telepito parancs a disztribuciohoz
    local id="" like=""
    if [ -r /etc/os-release ]; then
        id=$(. /etc/os-release; echo "${ID:-}"); like=$(. /etc/os-release; echo "${ID_LIKE:-}")
    fi
    case " $id $like " in
        *" arch "*)                    echo "sudo pacman -S --needed linuxptp pipewire pipewire-pulse wireplumber libpulse" ;;
        *" fedora "*|*" rhel "*)       echo "sudo dnf install linuxptp pipewire pipewire-pulseaudio wireplumber pulseaudio-utils" ;;
        *" suse "*|*" opensuse "*)     echo "sudo zypper install linuxptp pipewire pipewire-pulseaudio wireplumber pulseaudio-utils" ;;
        *" debian "*|*" ubuntu "*)     echo "sudo apt install linuxptp pipewire pipewire-pulse wireplumber libpipewire-0.3-modules pulseaudio-utils" ;;
        *)                             echo "(ismeretlen disztribucio: telepitsd a linuxptp, PipeWire >= 1.0, WirePlumber es pactl csomagokat)" ;;
    esac
}

check_deps() {                      # 0 = minden kotelezo megvan; kiirja az allapotot
    local ok=0 v m
    chk() { if [ "$2" = ok ]; then printf '  %-34s %s\n' "$1" "${3:-rendben}"; else printf '  %-34s HIANYZIK %s\n' "$1" "${3:-}"; ok=1; fi; }
    opt() { if [ "$2" = ok ]; then printf '  %-34s %s\n' "$1" "${3:-rendben}"; else printf '  %-34s nincs (%s)\n' "$1" "${3:-}"; fi; }
    if [ "${BASH_VERSINFO[0]}" -ge 4 ]; then chk "bash >= 4" ok "$BASH_VERSION"; else chk "bash >= 4" x "$BASH_VERSION"; fi
    if have systemctl && [ -d /run/systemd/system ]; then chk systemd ok; else chk systemd x; fi
    if have sudo; then chk sudo ok; else chk sudo x; fi
    if have ip; then chk "ip (iproute2)" ok; else chk "ip (iproute2)" x; fi
    if find_ptp4l > /dev/null; then chk "ptp4l (linuxptp)" ok "$(find_ptp4l)"; else chk "ptp4l (linuxptp)" x; fi
    v=$(pw_version)
    if [ -z "$v" ]; then chk "PipeWire >= 1.0" x
    elif ver_ge "$v" 1.0.0; then chk "PipeWire >= 1.0" ok "$v"
    else chk "PipeWire >= 1.0" x "(van: $v, tul regi)"; fi
    m=$(pw_module)
    if [ -n "$m" ]; then chk "PipeWire RTP/SAP modulok" ok; else chk "PipeWire RTP/SAP modulok" x; fi
    if pgrep -u "$(id -u)" -x pipewire > /dev/null 2>&1; then chk "PipeWire fut (felhasznaloi)" ok
    else chk "PipeWire fut (felhasznaloi)" x "(a hangszerver nem PipeWire, vagy nem fut)"; fi
    if have wireplumber || pgrep -u "$(id -u)" -x wireplumber > /dev/null 2>&1; then chk WirePlumber ok; else chk WirePlumber x; fi
    if have pactl; then opt pactl ok; else opt pactl x "az alapertelmezett kimenetet kezzel kell valasztani"; fi
    if nm_running; then opt NetworkManager ok; else opt NetworkManager x "PipeWire-ujrainditas kezzel az IP-cim utan"; fi
    return "$ok"
}

# ---- a telepitett tartalom ----

gen_pipewire() {                    # gen_pipewire <iface> <gmid>
    cat <<EOF
# aes67-laptop.sh altal telepitve (uninstall torli). PipeWire AES67 teszt-ado:
# L24, 48 kHz, 2 csatorna, 1 ms packet time, a PTP-idohoz kotve.

context.objects = [
    # Graf-meghajto a rendszerorarol: szoftveres ptp4l-lel ez maga a halozati PTP-ido.
    # NE legyen benne "object.export = true": attol ket PTP0-Driver jon letre.
    { factory = spa-node-factory
        args = {
            factory.name    = support.node.driver
            node.name       = PTP0-Driver
            node.group      = pipewire.ptp0
            priority.driver = 100000
            clock.name      = "clock.system.ptp0"
            clock.id        = "realtime"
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
# ptp4l: a laptop mint PTP grandmaster, AES67 media profile (A melleklet). Szoftveres
# idobelyegzessel a rendszerorat (UTC) osztja, ARB idoskalan.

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

gen_unit() {                        # gen_unit <ptp4l>
    cat <<EOF
# aes67-laptop.sh altal telepitve (uninstall torli).
# PTP grandmaster (AES67) a(z) %i interfeszen; az interfesszel egyutt all le.

[Unit]
Description=PTP grandmaster (AES67), %i
BindsTo=sys-subsystem-net-devices-%i.device
After=sys-subsystem-net-devices-%i.device

[Service]
ExecStart=$1 -f $GMCFG -i %i -m -q
Restart=always
RestartSec=3

[Install]
WantedBy=sys-subsystem-net-devices-%i.device
EOF
}

gen_dispatch() {                    # gen_dispatch <mac> <felhasznalo> <pipewire konfig>
    cat <<EOF
#!/bin/sh
# aes67-laptop.sh altal telepitve (uninstall torli). A NetworkManager hivja rootkent: ha az
# AES67 adapter felallt, a ptp4l elindul, a PipeWire-konfigban az interfesznev frissul (USB-port
# csere), es a felhasznalo PipeWire-je ujraindul (a SAP-modul csak IP-cimmel indul el).
IFACE="\$1"; ACTION="\$2"
MAC="$1"; USR="$2"; CONF="$3"
[ "\$ACTION" = up ] || exit 0
[ "\$(cat "/sys/class/net/\$IFACE/address" 2>/dev/null)" = "\$MAC" ] || exit 0
systemctl start "ptp4l-aes67@\$IFACE.service" || true
if [ -f "\$CONF" ] && ! grep -q "local.ifname *= *\"\$IFACE\"" "\$CONF"; then
    sed -i "s/local.ifname *= *\"[^\"]*\"/local.ifname = \"\$IFACE\"/" "\$CONF"
    chown "\$USR:" "\$CONF"
fi
UID_="\$(id -u "\$USR")"
for u in pipewire pipewire-pulse wireplumber; do
    runuser -u "\$USR" -- env XDG_RUNTIME_DIR="/run/user/\$UID_" systemctl --user try-restart "\$u.service" || true
done
EOF
}

# ---- parancsok ----

restart_pipewire() {                # a letezo felhasznaloi egysegek (le is lehetnek allitva)
    local u
    for u in pipewire pipewire-pulse wireplumber; do
        if systemctl --user cat "$u.service" > /dev/null 2>&1; then as_user systemctl --user restart "$u.service" || true; fi
    done
}

other_ptp4l() {                     # a szolgaltatason kivul futo ptp4l folyamatok
    local p
    for p in $(pgrep -x ptp4l 2> /dev/null); do
        systemctl status "$p" 2> /dev/null | grep -q 'ptp4l-aes67@' || ps -o pid=,args= -p "$p"
    done
}

drop_instance_links() {             # a ptp4l-aes67@ engedelyezesei (minden interfeszre)
    local l
    for l in /etc/systemd/system/*.wants/ptp4l-aes67@*.service; do rm_root "$l"; done
}

firewall_open() {                   # firewall_open <iface>: PTP (UDP 319-320) befele; feljegyzi
    local z
    if have firewall-cmd && systemctl is-active --quiet firewalld 2> /dev/null; then
        z=$(firewall-cmd --get-zone-of-interface="$1" 2> /dev/null || firewall-cmd --get-default-zone)
        if ! firewall-cmd --zone="$z" --query-port=319-320/udp > /dev/null 2>&1; then
            say "Tuzfal (firewalld, $z zona): UDP 319-320 megnyitasa"
            as_root firewall-cmd --zone="$z" --add-port=319-320/udp > /dev/null
            as_root firewall-cmd --permanent --zone="$z" --add-port=319-320/udp > /dev/null
            STATE_LINES+=("firewalld_zone=$z")
        fi
    elif have ufw && sudo -n true 2> /dev/null && sudo ufw status 2> /dev/null | grep -q 'Status: active'; then
        say "Tuzfal (ufw): UDP 319-320 megnyitasa a(z) $1 interfeszen"
        as_root ufw allow in on "$1" to any port 319:320 proto udp comment aes67-ptp > /dev/null
        STATE_LINES+=("ufw_iface=$1")
    fi
}

firewall_close() {
    local z i
    z=$(state_get firewalld_zone); i=$(state_get ufw_iface)
    if [ -n "$z" ] && have firewall-cmd; then
        say "Tuzfal (firewalld, $z zona): UDP 319-320 lezarasa"
        as_root firewall-cmd --zone="$z" --remove-port=319-320/udp > /dev/null 2>&1 || true
        as_root firewall-cmd --permanent --zone="$z" --remove-port=319-320/udp > /dev/null 2>&1 || true
    fi
    if [ -n "$i" ] && have ufw; then
        say "Tuzfal (ufw): a PTP-szabaly torlese"
        as_root ufw delete allow in on "$i" to any port 319:320 proto udp > /dev/null 2>&1 || true
    fi
}

cmd_deps() {
    say "Fuggosegek:"
    if check_deps; then say "Minden kotelezo fuggoseg megvan."; return 0; fi
    say ""; say "Telepites: $(distro_cmd)"
    return 1
}

cmd_install() {
    local ifc="" mode=E2E static=""
    while [ $# -gt 0 ]; do
        case $1 in
            -i)    ifc=${2:?-i utan interfesz kell}; shift 2 ;;
            --p2p) mode=P2P; shift ;;
            --ip)  static=${2:?--ip utan cim kell, pl. 192.168.88.2/24}; shift 2 ;;
            *)     die "ismeretlen kapcsolo: $1" ;;
        esac
    done
    user_paths
    if ! check_deps > /dev/null; then check_deps || true; die "hianyzo fuggoseg; telepites: $(distro_cmd)"; fi
    if [ -z "$ifc" ]; then
        ifc=$(pick_iface) || die "nem egyertelmu, melyik az AES67 interfesz; add meg: -i <interfesz> (ip -br link)"
    fi
    [ -e "/sys/class/net/$ifc" ] || die "nincs ilyen interfesz: $ifc"
    is_wired "$ifc" || warn "$ifc nem tunik vezetekes Ethernetnek (wifi-n a PTP es a multicast megbizhatatlan)"
    local ptp4l mac gmid me others msg
    ptp4l=$(find_ptp4l)
    mac=$(cat "/sys/class/net/$ifc/address")
    gmid=$(gmid_of "$ifc")
    me=$(id -un)
    others=$(other_ptp4l)
    if [ -n "$others" ]; then
        msg="kezzel inditott ptp4l fut, allitsd le elobb (Ctrl+C):"$'\n'"$others"
        if [ -n "$DRY" ]; then warn "$msg"; else die "$msg"; fi
    fi

    say "Telepites: $ifc ($mac), grandmaster $gmid, kesleltetesmeres $mode"
    [ -n "$DRY" ] || sudo -v
    STATE_LINES=("user=$me" "iface=$ifc" "mac=$mac")
    if [ -n "$(state_get gmdir_created)" ] || gmdir_ours; then STATE_LINES+=("gmdir_created=1"); fi

    rm_root "${LEGACY[@]}"
    drop_instance_links
    gen_gmcfg "$mode" | put_root_file "$GMCFG" 644
    gen_unit "$ptp4l" | put_root_file "$UNIT" 644
    if nm_running; then
        gen_dispatch "$mac" "$me" "$PW_CONF" | put_root_file "$DISPATCH" 755
        if [ "$(systemctl is-enabled NetworkManager-dispatcher.service 2> /dev/null || true)" = disabled ]; then
            as_root systemctl enable --now NetworkManager-dispatcher.service
            STATE_LINES+=("dispatcher_enabled=1")
        elif [ -n "$(state_get dispatcher_enabled)" ]; then
            STATE_LINES+=("dispatcher_enabled=1")
        fi
    else
        rm_root "$DISPATCH"
    fi
    as_root systemctl daemon-reload
    if ! nm_running; then as_root systemctl enable "ptp4l-aes67@$ifc.service"; fi
    as_root systemctl restart "ptp4l-aes67@$ifc.service"

    firewall_open "$ifc"
    if [ -n "$(state_get firewalld_zone)" ]; then STATE_LINES+=("firewalld_zone=$(state_get firewalld_zone)"); fi
    if [ -n "$(state_get ufw_iface)" ]; then STATE_LINES+=("ufw_iface=$(state_get ufw_iface)"); fi

    if nm_running; then
        local profs; profs=$(nm_profiles_for "$mac" "$ifc")
        if [ -z "$profs" ] || [ "$profs" = "$NM_PROFILE" ]; then
            if [ -z "$profs" ]; then
                say "NetworkManager-profil: $NM_PROFILE (${static:-DHCP}, nem alapertelmezett utvonal)"
                if [ -n "$static" ]; then
                    as_user nmcli con add type ethernet con-name "$NM_PROFILE" ethernet.mac-address "$mac" \
                        ipv4.method manual ipv4.addresses "$static" ipv4.never-default yes ipv6.method disabled
                else
                    as_user nmcli con add type ethernet con-name "$NM_PROFILE" ethernet.mac-address "$mac" \
                        ipv4.method auto ipv4.never-default yes ipv6.method disabled
                fi
            fi
            STATE_LINES+=("nm_profile=$NM_PROFILE")
        else
            say "NetworkManager-profil(ok) mar van(nak) az adapterhez: $(paste -sd, <<< "$profs") - valtozatlan"
            [ -z "$static" ] || warn "--ip figyelmen kivul hagyva, mert mar van profil"
        fi
    fi

    printf '%s\n' "# aes67-laptop.sh telepitesi feljegyzes (uninstall hasznalja)" "${STATE_LINES[@]}" |
        put_root_file "$STATE" 644

    gen_pipewire "$ifc" "$gmid" | put_user_file "$PW_CONF"
    rm_user "$PW_OLD"
    restart_pipewire
    if have pactl; then                 # a WirePlumber az ujrainditas utan nehany masodpercig nem fogadja
        if [ -n "$DRY" ]; then as_user pactl set-default-sink aes67-sink
        else
            local i ok=""
            for i in $(seq 20); do
                if pactl set-default-sink aes67-sink 2> /dev/null; then ok=1; break; fi
                sleep 0.5
            done
            [ -n "$ok" ] || warn "az aes67-sink nem lett alapertelmezett (pactl list short sinks; journalctl --user -u pipewire)"
        fi
    fi
    nm_running || say "NetworkManager nelkul: ha az interfesz kesobb kap IP-cimet, inditsd ujra a PipeWire-t (systemctl --user restart pipewire)."
    say "Kesz. Allapot: $0 status   Visszaallitas: $0 uninstall"
}

cmd_uninstall() {
    user_paths
    say "Visszaallitas gyari allapotra"
    [ -n "$DRY" ] || sudo -v
    as_root systemctl stop 'ptp4l-aes67@*.service' || true
    drop_instance_links
    firewall_close
    if [ -n "$(state_get dispatcher_enabled)" ]; then as_root systemctl disable NetworkManager-dispatcher.service || true; fi
    rm_root "$UNIT" "$GMCFG" "$DISPATCH" "${LEGACY[@]}"
    if [ -n "$(state_get gmdir_created)" ]; then as_root rmdir --ignore-fail-on-non-empty "$GMDIR" 2> /dev/null || true; fi
    as_root systemctl daemon-reload
    as_root systemctl reset-failed 'ptp4l-aes67@*.service' 2> /dev/null || true

    local prof p mac
    prof=$(state_get nm_profile); mac=$(state_get mac)
    if [ -n "$prof" ] && nm_running && nmcli -g NAME con show 2> /dev/null | grep -qx "$prof"; then
        as_user nmcli con delete "$prof"
    fi
    if [ -n "$mac" ]; then
        for p in $(nm_profiles_for "$mac" "$(state_get iface)"); do
            [ "$p" = "$prof" ] || say "Megjegyzes: a(z) \"$p\" NetworkManager-profilt nem ez a szkript hozta letre, megmarad (torles: nmcli con delete \"$p\")"
        done
    fi
    rm_root "$STATE"
    as_root rmdir "$STATE_DIR" 2> /dev/null || true

    # korabbi valtozat a kernel TAI-offsetet 37-re allitotta; a gyari (rendszerinditas utani) ertek 0
    if have python3 && [ -z "$DRY" ]; then
        sudo python3 - <<'EOF' || true
import ctypes, ctypes.util
class TV(ctypes.Structure): _fields_ = [("s", ctypes.c_long), ("us", ctypes.c_long)]
class TX(ctypes.Structure):
    _fields_ = [("modes", ctypes.c_uint), ("offset", ctypes.c_long), ("freq", ctypes.c_long),
                ("maxerror", ctypes.c_long), ("esterror", ctypes.c_long), ("status", ctypes.c_int),
                ("constant", ctypes.c_long), ("precision", ctypes.c_long), ("tolerance", ctypes.c_long),
                ("time", TV), ("tick", ctypes.c_long), ("ppsfreq", ctypes.c_long), ("jitter", ctypes.c_long),
                ("shift", ctypes.c_int), ("stabil", ctypes.c_long), ("jitcnt", ctypes.c_long),
                ("calcnt", ctypes.c_long), ("errcnt", ctypes.c_long), ("stbcnt", ctypes.c_long),
                ("tai", ctypes.c_int), ("pad", ctypes.c_int * 11)]
libc = ctypes.CDLL(ctypes.util.find_library("c"))
tx = TX(); libc.adjtimex(ctypes.byref(tx))
if tx.tai != 0:
    tx = TX(); tx.modes = 0x0080; tx.constant = 0; libc.adjtimex(ctypes.byref(tx))  # ADJ_TAI
EOF
    fi

    rm_user "$PW_CONF" "$PW_OLD"
    if [ -d "$PW_DIR" ]; then as_user rmdir --ignore-fail-on-non-empty "$PW_DIR" "$(dirname "$PW_DIR")"; fi
    # WirePlumber: az aes67-sinkre vonatkozo megjegyzett beallitasok (alapertelmezes, celok)
    as_user systemctl --user stop wireplumber.service 2> /dev/null || true
    local f
    for f in "$WP_STATE/default-nodes" "$WP_STATE/stream-properties"; do
        if [ -f "$f" ] && grep -q aes67 "$f"; then as_user sed -i '/aes67/d' "$f"; fi
    done
    restart_pipewire
    say "Kesz: minden AES67-beallitas torolve."
}

show() { printf '  %-52s %s\n' "$1" "$2"; }
exists() { if [ -e "$1" ]; then echo "VAN"; else echo "-"; fi; }

cmd_status() {
    user_paths
    local mac ifc
    mac=$(state_get mac); ifc=""
    if [ -n "$mac" ]; then ifc=$(iface_by_mac "$mac" || true); fi
    say "Telepites: $( [ -e "$STATE" ] && echo "van (adapter $mac, most: ${ifc:-nincs bedugva})" || echo nincs)"
    show "$PW_CONF" "$(exists "$PW_CONF")"
    show "$GMCFG" "$(exists "$GMCFG")"
    if [ -e "$GMCFG" ]; then show "  kesleltetesmeres" "$(awk '$1=="delay_mechanism"{print $2}' "$GMCFG")"; fi
    show "$UNIT" "$(exists "$UNIT")"
    show "$DISPATCH" "$(exists "$DISPATCH")"
    show "$STATE" "$(exists "$STATE")"
    local f
    for f in "${LEGACY[@]}" "$PW_OLD"; do
        if [ -e "$f" ]; then show "$f (regi valtozat)" "VAN"; fi
    done
    for f in /etc/systemd/system/*.wants/ptp4l-aes67@*.service; do
        if [ -L "$f" ]; then show "engedelyezve" "$f"; fi
    done
    local u
    for u in $(systemctl list-units --all --plain --no-legend 'ptp4l-aes67@*' 2> /dev/null | awk '{print $1}'); do
        show "$u" "$(systemctl is-active "$u" 2> /dev/null || true)"
    done
    local others; others=$(other_ptp4l)
    if [ -n "$others" ]; then show "szolgaltatason kivuli ptp4l" "$others"; fi
    if [ -n "$(state_get firewalld_zone)" ]; then show "tuzfal (firewalld)" "UDP 319-320 nyitva ($(state_get firewalld_zone))"; fi
    if [ -n "$(state_get ufw_iface)" ]; then show "tuzfal (ufw)" "UDP 319-320 nyitva"; fi
    if [ -n "$mac" ]; then show "NetworkManager-profil(ok)" "$(nm_profiles_for "$mac" "${ifc:-}" | paste -sd, -)"; fi
    if have pactl; then show "alapertelmezett hangkimenet" "$(pactl get-default-sink 2> /dev/null || echo ?)"; fi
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
    status) cmd_status ;;
    deps)   cmd_deps ;;
    *)      sed -n '4,16p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
