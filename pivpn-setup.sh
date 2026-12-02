#!/usr/bin/env bash
# pivpn-setup.sh - set static IP + install PiVPN (WireGuard) unattended.
# Detects how the network adapter is configured (netplan / NetworkManager /
# systemd-networkd / ifupdown / dhcpcd) and pins the current address.
#
# Usage: curl -fsSL https://raw.githubusercontent.com/Goeroesmonk/scripts/main/pivpn-setup.sh | sudo bash
# Override defaults with env vars, e.g.:
# By default the IP currently leased from the router is made static.
#   sudo PIVPN_HOST=vpn.example.com PIVPN_PORT=51820 STATIC_IP=192.168.178.50 bash pivpn-setup.sh
set -euo pipefail

PIVPN_HOST="${PIVPN_HOST:-scp.woudvpn.nl}"
PIVPN_PORT="${PIVPN_PORT:-2552}"
PIVPN_DNS="${PIVPN_DNS:-1.1.1.1}"
PIVPN_NET="${PIVPN_NET:-10.6.0.0}"
STATIC_IP="${STATIC_IP:-}"   # empty = keep the IP the router gave (DHCP lease)
PREFIX="${PREFIX:-}"
GATEWAY="${GATEWAY:-}"                       # auto-detected if empty
SKIP_STATIC="${SKIP_STATIC:-0}"
RUN_USER="${SUDO_USER:-$(logname 2>/dev/null || echo root)}"

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || die "run as root (sudo)"

# ---------- 1. inspect network adapter ----------
IFACE="$(ip -4 route show default | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1);exit}}')"
[ -n "$IFACE" ] || die "no default-route interface found"
CUR_CIDR="$(ip -4 -o addr show dev "$IFACE" scope global | awk '{print $4}' | head -1)"
[ -n "$GATEWAY" ] || GATEWAY="$(ip -4 route show default dev "$IFACE" | awk '{print $3}' | head -1)"
DYNAMIC="$(ip -4 -o addr show dev "$IFACE" scope global | grep -c dynamic || true)"
[ -n "$STATIC_IP" ] || STATIC_IP="${CUR_CIDR%/*}"
[ -n "$PREFIX" ] || PREFIX="${CUR_CIDR#*/}"
[ -n "$STATIC_IP" ] && [ -n "$PREFIX" ] || die "no current IPv4 address to pin; set STATIC_IP and PREFIX"

log "Adapter: $IFACE | current: ${CUR_CIDR:-none} | gateway: $GATEWAY | dhcp-lease: $([ "$DYNAMIC" -gt 0 ] && echo yes || echo no)"

detect_manager() {
  if command -v netplan >/dev/null && ls /etc/netplan/*.yaml >/dev/null 2>&1; then echo netplan
  elif command -v nmcli >/dev/null && systemctl is-active --quiet NetworkManager; then echo networkmanager
  elif systemctl is-active --quiet systemd-networkd; then echo networkd
  elif [ -f /etc/network/interfaces ] && grep -q "$IFACE" /etc/network/interfaces /etc/network/interfaces.d/* 2>/dev/null; then echo ifupdown
  elif [ -f /etc/dhcpcd.conf ]; then echo dhcpcd
  else echo unknown; fi
}
MANAGER="$(detect_manager)"
log "Network manager: $MANAGER"

# ---------- 2. static IP ----------
set_static() {
  local ts; ts="$(date +%s)"
  case "$MANAGER" in
    netplan)
      mkdir -p /root/netplan-backup-"$ts"; cp /etc/netplan/*.yaml /root/netplan-backup-"$ts"/
      for f in /etc/netplan/*.yaml; do mv "$f" "$f.bak-$ts"; done
      cat > /etc/netplan/01-static.yaml <<EOF
network:
  version: 2
  ethernets:
    $IFACE:
      dhcp4: false
      addresses: [$STATIC_IP/$PREFIX]
      routes:
        - to: default
          via: $GATEWAY
      nameservers:
        addresses: [$PIVPN_DNS, $GATEWAY]
EOF
      chmod 600 /etc/netplan/01-static.yaml
      netplan generate
      netplan apply ;;
    networkmanager)
      CON="$(nmcli -g GENERAL.CONNECTION device show "$IFACE")"
      [ -n "$CON" ] || die "no NM connection on $IFACE"
      nmcli con mod "$CON" ipv4.method manual ipv4.addresses "$STATIC_IP/$PREFIX" \
        ipv4.gateway "$GATEWAY" ipv4.dns "$PIVPN_DNS $GATEWAY"
      nmcli con up "$CON" ;;
    networkd)
      mkdir -p /etc/systemd/network
      cat > /etc/systemd/network/10-static-"$IFACE".network <<EOF
[Match]
Name=$IFACE
[Network]
Address=$STATIC_IP/$PREFIX
Gateway=$GATEWAY
DNS=$PIVPN_DNS
DNS=$GATEWAY
EOF
      systemctl restart systemd-networkd ;;
    ifupdown)
      cp /etc/network/interfaces /etc/network/interfaces.bak-"$ts"
      # drop existing stanza for this iface, then append static one
      sed -i -E "/^(auto|allow-hotplug) $IFACE\$/d; /^iface $IFACE /,/^(auto|allow-hotplug|iface) /{/^iface $IFACE /d;/^[[:space:]]+/d}" /etc/network/interfaces
      cat >> /etc/network/interfaces <<EOF

auto $IFACE
iface $IFACE inet static
    address $STATIC_IP/$PREFIX
    gateway $GATEWAY
    dns-nameservers $PIVPN_DNS $GATEWAY
EOF
      ip addr flush dev "$IFACE"; ifdown "$IFACE" 2>/dev/null || true; ifup "$IFACE" ;;
    dhcpcd)
      cp /etc/dhcpcd.conf /etc/dhcpcd.conf.bak-"$ts"
      cat >> /etc/dhcpcd.conf <<EOF

interface $IFACE
static ip_address=$STATIC_IP/$PREFIX
static routers=$GATEWAY
static domain_name_servers=$PIVPN_DNS $GATEWAY
EOF
      systemctl restart dhcpcd ;;
    *) die "unknown network manager - set the static IP by hand, then rerun with SKIP_STATIC=1" ;;
  esac
}

if [ "$SKIP_STATIC" = "1" ]; then
  log "Skipping static IP (SKIP_STATIC=1)"
elif [ "${CUR_CIDR%/*}" = "$STATIC_IP" ] && [ "$DYNAMIC" -eq 0 ]; then
  log "Already static on $STATIC_IP"
else
  log "Setting static IP $STATIC_IP/$PREFIX via $MANAGER (SSH may drop for a moment)"
  set_static
  sleep 5
  ip -4 -o addr show dev "$IFACE" | grep -q "$STATIC_IP" || die "static IP not applied"
  ping -c1 -W3 "$GATEWAY" >/dev/null || die "gateway $GATEWAY unreachable after change"
fi

# ---------- 3. PiVPN ----------
log "Installing PiVPN (WireGuard)"
CONF="$(mktemp)"
cat > "$CONF" <<EOF
IPv4dev=$IFACE
install_user=$RUN_USER
VPN=wireguard
pivpnPORT=$PIVPN_PORT
pivpnDNS1=$PIVPN_DNS
pivpnHOST=$PIVPN_HOST
pivpnPROTO=udp
pivpnNET=$PIVPN_NET
subnetClass=24
ALLOWED_IPS="0.0.0.0/0, ::/0"
UNATTUPG=1
pivpnenableipv6=0
pivpnforceipv6route=0
pivpnPERSISTENTKEEPALIVE=25
EOF
curl -fsSL https://install.pivpn.io -o /tmp/pivpn-install.sh
bash /tmp/pivpn-install.sh --unattended "$CONF"
rm -f "$CONF"

echo
echo "Done. Add a client with: pivpn add -n NAME"
echo "Router: forward UDP $PIVPN_PORT -> $STATIC_IP"
