#!/usr/bin/env bash
set -euo pipefail

# -------------------------
# CONFIG (edit before run if you want)
# -------------------------
WG_IF="wg0"
WG_PORT="51820"
WG_NET="10.66.66.0/24"         # network for wireguard
WG_SERVER_ADDR="10.66.66.1"   # server IP inside WG
CLIENT_COUNT=5
CLIENT_BASE_IP=2              # clients will get .2 .. .6
KEY_DIR="/etc/wireguard/keys"
OUT_DIR="$(pwd)"              # where client1.txt..client5.txt will be written
SAVE_IPTABLES=true            # save iptables rules with netfilter-persistent
# -------------------------

# helper
die(){ echo "ERROR: $*" >&2; exit 1; }

if [ "$(id -u)" -ne 0 ]; then
  die "This script must be run as root."
fi

# Detect public interface and public IP (best-effort)
PUB_IF="$(ip route get 1.1.1.1 2>/dev/null | awk '/dev/ {for(i=1;i<=NF;i++){if($i=="dev"){print $(i+1); exit}}}')" || true
if [ -z "$PUB_IF" ]; then
  PUB_IF="$(ip route | awk '/default/ {print $5; exit}')" || true
fi
# public ip
PUB_IP=""
if command -v curl >/dev/null 2>&1; then
  PUB_IP="$(curl -s --max-time 5 https://ifconfig.co || true)"
fi
if [ -z "$PUB_IP" ]; then
  # fallback to route query
  PUB_IP="$(ip route get 1.1.1.1 2>/dev/null | awk '/src/ {for(i=1;i<=NF;i++){if($i=="src"){print $(i+1); exit}}}')" || true
fi
if [ -z "$PUB_IP" ]; then
  echo "Warning: Could not determine public IP automatically. You may need to edit the client files to set the correct endpoint."
fi

echo "Using public interface: ${PUB_IF:-<unknown>}"
echo "Detected public IP: ${PUB_IP:-<unknown>}"
echo "WireGuard iface: $WG_IF port: $WG_PORT"
echo "Output directory (client files): $OUT_DIR"

# Install dependencies
apt-get update
apt-get install -y wireguard qrencode iptables iproute2 >/dev/null

if $SAVE_IPTABLES ; then
  apt-get install -y netfilter-persistent iptables-persistent >/dev/null || true
fi

mkdir -p "$KEY_DIR"
chmod 700 "$KEY_DIR"

# Generate server keys
SERVER_PRIV="$KEY_DIR/server_private.key"
SERVER_PUB="$KEY_DIR/server_public.key"
if [ ! -f "$SERVER_PRIV" ]; then
  wg genkey | tee "$SERVER_PRIV" | wg pubkey > "$SERVER_PUB"
  chmod 600 "$SERVER_PRIV" "$SERVER_PUB"
fi
SERVER_PRIV_KEY="$(cat "$SERVER_PRIV")"
SERVER_PUB_KEY="$(cat "$SERVER_PUB")"

# Prepare client keys and peer definitions
declare -a CLIENT_PRIV_KEYS
declare -a CLIENT_PUB_KEYS
declare -a CLIENT_IPS

for i in $(seq 1 $CLIENT_COUNT); do
  idx=$((CLIENT_BASE_IP + i - 1))
  client_priv="$KEY_DIR/client${i}_private.key"
  client_pub="$KEY_DIR/client${i}_public.key"
  if [ ! -f "$client_priv" ]; then
    wg genkey | tee "$client_priv" | wg pubkey > "$client_pub"
    chmod 600 "$client_priv" "$client_pub"
  fi
  CLIENT_PRIV_KEYS[$i]="$(cat "$client_priv")"
  CLIENT_PUB_KEYS[$i]="$(cat "$client_pub")"
  CLIENT_IPS[$i]="10.66.66.$idx"
done

# Write server wg config
WG_CONF="/etc/wireguard/${WG_IF}.conf"

echo "Writing server config to $WG_CONF"
cat > "$WG_CONF" <<EOF
[Interface]
Address = ${WG_SERVER_ADDR}/24
ListenPort = ${WG_PORT}
PrivateKey = ${SERVER_PRIV_KEY}
SaveConfig = true
# PostUp/PostDown will be filled by commands below (we add iptables rules separately)
EOF

# append peers
for i in $(seq 1 $CLIENT_COUNT); do
  peer_ip="${CLIENT_IPS[$i]}/32"
  peer_pub="${CLIENT_PUB_KEYS[$i]}"
  cat >> "$WG_CONF" <<EOF

[Peer]
# client${i}
PublicKey = ${peer_pub}
AllowedIPs = ${peer_ip}
EOF
done

chmod 600 "$WG_CONF"
chown root:root "$WG_CONF"

# Enable ip forwarding
echo "Enabling IP forwarding..."
sysctl -w net.ipv4.ip_forward=1
grep -q '^net.ipv4.ip_forward=1' /etc/sysctl.conf || echo 'net.ipv4.ip_forward=1' >> /etc/sysctl.conf

# Set up NAT (iptables) using detected public interface if available
if [ -n "$PUB_IF" ]; then
  echo "Setting up iptables NAT (POSTROUTING MASQUERADE) on $PUB_IF"
  iptables -t nat -A POSTROUTING -o "$PUB_IF" -s "${WG_NET}" -j MASQUERADE || true
  iptables -A FORWARD -i "$PUB_IF" -o "$WG_IF" -m state --state RELATED,ESTABLISHED -j ACCEPT || true
  iptables -A FORWARD -i "$WG_IF" -o "$PUB_IF" -j ACCEPT || true

  if $SAVE_IPTABLES ; then
    iptables-save > /etc/iptables/rules.v4
    # netfilter-persistent should load rules on boot
  fi
else
  echo "Warning: public interface not detected; skipping automatic iptables NAT. You must add NAT manually so clients can access the internet."
fi

# Bring up wg interface now (wg-quick)
echo "Bringing up $WG_IF (wg-quick)..."
if systemctl is-enabled wg-quick@"$WG_IF" >/dev/null 2>&1; then
  systemctl stop wg-quick@"$WG_IF" || true
fi
systemctl enable wg-quick@"$WG_IF" --now || (echo "Failed to enable/start wg-quick. You can run: wg-quick up $WG_IF" >&2)

# Add server listen port firewall exception (iptables)
if [ -n "$PUB_IF" ]; then
  iptables -C INPUT -p udp --dport "$WG_PORT" -j ACCEPT 2>/dev/null || iptables -I INPUT 1 -p udp --dport "$WG_PORT" -j ACCEPT
  if $SAVE_IPTABLES ; then
    iptables-save > /etc/iptables/rules.v4
  fi
fi

# Generate client files: both standard .conf and MikroTik CLI
for i in $(seq 1 $CLIENT_COUNT); do
  CLIENT_NAME="client${i}"
  CLIENT_PRIV="${CLIENT_PRIV_KEYS[$i]}"
  CLIENT_PUB="${CLIENT_PUB_KEYS[$i]}"
  CLIENT_ADDR="${CLIENT_IPS[$i]}/32"

  # client wg conf (for devices)
  CLIENT_CONF="${OUT_DIR}/${CLIENT_NAME}.conf"
  cat > "$CLIENT_CONF" <<EOF
[Interface]
PrivateKey = ${CLIENT_PRIV}
Address = ${CLIENT_ADDR}
DNS = 1.1.1.1

[Peer]
PublicKey = ${SERVER_PUB_KEY}
Endpoint = ${PUB_IP}:${WG_PORT}
AllowedIPs = 0.0.0.0/0, ::/0
PersistentKeepalive = 25
EOF

  # MikroTik CLI script (RouterOS v7+)
  MIKROTIK_FILE="${OUT_DIR}/${CLIENT_NAME}.txt"
  cat > "$MIKROTIK_FILE" <<EOF
# MikroTik RouterOS WireGuard client script for ${CLIENT_NAME}
# Paste the commands below into MikroTik terminal (RouterOS v7+).
# Note: replace endpoint address if server public IP detected incorrectly.

# 1) Create WireGuard interface and set client's private key
/interface/wireguard add name=wg-${CLIENT_NAME} listen-port=0 mtu=1420 private-key="${CLIENT_PRIV}"

# 2) Assign IP address to the WireGuard interface (client IP)
# Use /32 for single-host address
/ip/address add address=${CLIENT_ADDR} interface=wg-${CLIENT_NAME}

# 3) Add peer (server public key, allowed-addresses, endpoint and keepalive)
# If you want only route subnet(s) through WG, change allowed-addresses accordingly.
# For full-tunnel set allowed-addresses=0.0.0.0/0
/interface/wireguard peers add interface=wg-${CLIENT_NAME} public-key="${SERVER_PUB_KEY}" allowed-address=0.0.0.0/0 endpoint-address=${PUB_IP} endpoint-port=${WG_PORT} persistent-keepalive=25

# 4) (Optional) add default route to route all traffic via WireGuard (only if full-tunnel desired)
# ip route add dst-address=0.0.0.0/0 gateway=${CLIENT_ADDR} distance=1

# End of script for ${CLIENT_NAME}
EOF

  chmod 600 "$CLIENT_CONF" "$MIKROTIK_FILE"
  echo "Wrote: $CLIENT_CONF  and  $MIKROTIK_FILE"
done

echo
echo "Done. Server public key: ${SERVER_PUB_KEY}"
echo "Server wg config: $WG_CONF"
echo "Client files: ${OUT_DIR}/client1.txt .. client${CLIENT_COUNT}.txt  (also client1.conf .. client${CLIENT_COUNT}.conf)"
echo
echo "Notes:"
echo " * If public IP detection failed, edit client .conf files and MikroTik scripts to set Endpoint = <your-server-ip>:${WG_PORT}"
echo " * MikroTik RouterOS: paste the contents of clientX.txt into the MikroTik CLI (v7+)."
echo " * On some MikroTik setups you may need to disable firewall rules or add appropriate routes to allow outgoing UDP to the server endpoint."
echo " * To revoke a client later: remove its [Peer] block from $WG_CONF and run 'wg syncconf $WG_IF <(wg-quick strip $WG_IF)' or restart wg-quick: 'systemctl restart wg-quick@$WG_IF'."
