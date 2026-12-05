#!/bin/sh
# Starts one end of the WireGuard tunnel.
#
#   entrypoint.sh gateway   runs on the intranet side (vpn-server)
#   entrypoint.sh client    runs on the offsite side (wfh-vpn)
#
# Settings come from environment variables set in compose.yml:
#   WG_CONF         path to the WireGuard config for this end
#   WG_ADDRESS      this end's address inside the tunnel, e.g. 10.78.9.1/24
#   FORWARD_PORT    (gateway only) port to listen on inside the tunnel, e.g. 5432
#   FORWARD_TARGET  (gateway only) where to hand that traffic, e.g. postgres:5432
set -eu

role="${1:?usage: entrypoint.sh gateway|client}"

echo "[vpn:$role] creating WireGuard interface wg0"
ip link add wg0 type wireguard
wg setconf wg0 "$WG_CONF"
ip address add "$WG_ADDRESS" dev wg0
ip link set wg0 mtu 1380 up
# "ip address add" with a /24 already adds the route for the tunnel network.

wg show wg0

if [ "$role" = "gateway" ]; then
  # The gateway listens on its tunnel address only (never on the internet-facing
  # address) and hands each connection to the primary database on the intranet.
  # The database then sees the connection coming from the gateway's intranet address.
  tunnel_ip="${WG_ADDRESS%%/*}"
  echo "[vpn:gateway] forwarding ${tunnel_ip}:${FORWARD_PORT} -> ${FORWARD_TARGET}"
  exec socat "TCP-LISTEN:${FORWARD_PORT},bind=${tunnel_ip},fork,reuseaddr,so-keepalive" "TCP:${FORWARD_TARGET},so-keepalive"
fi

echo "[vpn:client] tunnel up; keeping the container running"
exec tail -f /dev/null
