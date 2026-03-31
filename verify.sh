#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

if [[ -f .env ]]; then
  set -a
  # shellcheck disable=SC1091
  source ./.env
  set +a
fi

PROXY_MARK="${PROXY_MARK:-1}"
ROUTE_TABLE="${ROUTE_TABLE:-100}"
XRAY_CONTAINER_NAME="${XRAY_CONTAINER_NAME:-xray-gw}"
TEST_CONTAINER="${1:-}"

echo "== config.json =="
python3 -m json.tool config.json >/dev/null && echo "config.json: OK" || echo "config.json: BROKEN"

echo
printf '== sysctl ==\n'
sysctl net.ipv4.tcp_fwmark_accept net.ipv4.fwmark_reflect net.ipv4.conf.all.rp_filter net.ipv4.conf.default.rp_filter

echo
printf '== policy routing ==\n'
ip -4 rule show | grep -E "lookup ${ROUTE_TABLE}|lookup local|lookup main|lookup default" || true
ip -4 route show table "$ROUTE_TABLE" || true

echo
printf '== iptables (nat) ==\n'
iptables -t nat -L XRAY_GATEWAY_TCP -n -v || true

echo
printf '== iptables (mangle) ==\n'
iptables -t mangle -L XRAY_GATEWAY_UDP -n -v || true

echo
printf '== docker ==\n'
docker ps --filter "name=${XRAY_CONTAINER_NAME}" --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}'

echo
printf '== recent xray logs ==\n'
docker logs --since=20s "$XRAY_CONTAINER_NAME" 2>&1 | tail -n 50 || true

if [[ -n "$TEST_CONTAINER" ]]; then
  echo
  printf '== container egress test (%s) ==\n' "$TEST_CONTAINER"
  PID=$(docker inspect -f '{{.State.Pid}}' "$TEST_CONTAINER")
  nsenter -t "$PID" -n curl -4 --connect-timeout 10 -fsS https://ifconfig.me/ip && echo
fi
