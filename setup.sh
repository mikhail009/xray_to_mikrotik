#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

ACTION="${1:-install}"

if [[ -f .env ]]; then
  set -a
  # shellcheck disable=SC1091
  source ./.env
  set +a
fi

required_vars=(
  VPS_IP VPS_PORT VLESS_UUID VLESS_SERVER_NAME REALITY_PUBLIC_KEY REALITY_SHORT_ID
)

for v in "${required_vars[@]}"; do
  if [[ -z "${!v:-}" ]]; then
    echo "ERROR: variable $v is required in .env" >&2
    exit 1
  fi
done

PROXY_MARK="${PROXY_MARK:-1}"
ROUTE_TABLE="${ROUTE_TABLE:-100}"
TPROXY_PORT="${TPROXY_PORT:-12345}"
REDIRECT_PORT="${REDIRECT_PORT:-12346}"
XRAY_CONTAINER_NAME="${XRAY_CONTAINER_NAME:-xray-gw}"
XRAY_SYSCTL_FILE="/etc/sysctl.d/98-xray-gateway.conf"

DEFAULT_BYPASS_CIDRS=(
  0.0.0.0/8
  10.0.0.0/8
  100.64.0.0/10
  127.0.0.0/8
  169.254.0.0/16
  172.16.0.0/12
  192.168.0.0/16
  224.0.0.0/4
  240.0.0.0/4
  255.255.255.255/32
)

split_csv() {
  local raw="${1:-}"
  raw="${raw// /}"
  if [[ -z "$raw" ]]; then
    return 0
  fi
  IFS=',' read -r -a parts <<< "$raw"
  for item in "${parts[@]}"; do
    [[ -n "$item" ]] && printf '%s\n' "$item"
  done
}

unique_lines() {
  awk 'NF && !seen[$0]++'
}

build_bypass_list() {
  {
    printf '%s\n' "${DEFAULT_BYPASS_CIDRS[@]}"
    printf '%s/32\n' "$VPS_IP"
    split_csv "${LOCAL_BYPASS_CIDRS:-}"
    split_csv "${EXTRA_BYPASS_CIDRS:-}"
  } | unique_lines
}

build_source_subnets() {
  {
    split_csv "${DOCKER_SUBNETS:-}"
    split_csv "${LAN_SOURCE_CIDRS:-}"
  } | unique_lines
}

build_source_ifaces() {
  split_csv "${LAN_INTERFACES:-}" | unique_lines
}

render_config() {
  local bypass_json flow_json_line
  bypass_json="$(build_bypass_list | python3 -c 'import json,sys; items=[line.strip() for line in sys.stdin if line.strip()]; print(json.dumps(items, ensure_ascii=False, indent=10))')"

  if [[ -n "${VLESS_FLOW:-}" ]]; then
    flow_json_line=$(printf ',\n                "flow": "%s"' "$VLESS_FLOW")
  else
    flow_json_line=""
  fi

  export RENDER_VPS_IP="$VPS_IP"
  export RENDER_VPS_PORT="$VPS_PORT"
  export RENDER_VLESS_UUID="$VLESS_UUID"
  export RENDER_VLESS_SERVER_NAME="$VLESS_SERVER_NAME"
  export RENDER_REALITY_PUBLIC_KEY="$REALITY_PUBLIC_KEY"
  export RENDER_REALITY_SHORT_ID="$REALITY_SHORT_ID"
  export RENDER_PROXY_MARK="$PROXY_MARK"
  export RENDER_TPROXY_PORT="$TPROXY_PORT"
  export RENDER_REDIRECT_PORT="$REDIRECT_PORT"
  export RENDER_FLOW_JSON_LINE="$flow_json_line"
  export RENDER_BYPASS_JSON="$bypass_json"

  python3 - <<'PY'
from pathlib import Path
from string import Template
import json
import os

tpl = Template(Path("config.json.template").read_text())
out = tpl.safe_substitute(
    VPS_IP=os.environ["RENDER_VPS_IP"],
    VPS_PORT=os.environ["RENDER_VPS_PORT"],
    VLESS_UUID=os.environ["RENDER_VLESS_UUID"],
    VLESS_SERVER_NAME=os.environ["RENDER_VLESS_SERVER_NAME"],
    REALITY_PUBLIC_KEY=os.environ["RENDER_REALITY_PUBLIC_KEY"],
    REALITY_SHORT_ID=os.environ["RENDER_REALITY_SHORT_ID"],
    PROXY_MARK=os.environ["RENDER_PROXY_MARK"],
    TPROXY_PORT=os.environ["RENDER_TPROXY_PORT"],
    REDIRECT_PORT=os.environ["RENDER_REDIRECT_PORT"],
    FLOW_JSON_LINE=os.environ["RENDER_FLOW_JSON_LINE"],
    BYPASS_JSON=os.environ["RENDER_BYPASS_JSON"],
)
json.loads(out)
Path("config.json").write_text(out)
print("Rendered config.json")
PY
}

write_sysctl_conf() {
  local tmp iface
  tmp="$(mktemp)"
  {
    echo "net.ipv4.tcp_fwmark_accept=1"
    echo "net.ipv4.fwmark_reflect=1"
    echo "net.ipv4.conf.all.rp_filter=0"
    echo "net.ipv4.conf.default.rp_filter=0"
    for iface_path in /proc/sys/net/ipv4/conf/*; do
      iface="$(basename "$iface_path")"
      echo "net.ipv4.conf.${iface}.rp_filter=0"
    done
  } > "$tmp"
  install -m 0644 "$tmp" "$XRAY_SYSCTL_FILE"
  rm -f "$tmp"
  sysctl --system >/dev/null
  echo "Applied sysctl from $XRAY_SYSCTL_FILE"
}

ensure_ip_rule_and_route() {
  ip -4 rule show | grep -qE "fwmark 0x$(printf '%x' "$PROXY_MARK") .* lookup $ROUTE_TABLE" || \
    ip -4 rule add fwmark "$PROXY_MARK" lookup "$ROUTE_TABLE" priority 32765

  if ! ip -4 route show table "$ROUTE_TABLE" | grep -q '^local default dev lo'; then
    ip -4 route replace local default dev lo table "$ROUTE_TABLE"
  fi

  echo "Applied ip rule / route table $ROUTE_TABLE"
}

ensure_chain() {
  local table="$1" chain="$2"
  iptables -t "$table" -N "$chain" 2>/dev/null || true
  iptables -t "$table" -F "$chain"
}

append_rule() {
  local table="$1"
  shift
  if ! iptables -t "$table" -C "$@" 2>/dev/null; then
    iptables -t "$table" -A "$@"
  fi
}

apply_iptables() {
  local cidr src iface
  ensure_chain mangle XRAY_GATEWAY_UDP
  ensure_chain nat XRAY_GATEWAY_TCP

  while read -r cidr; do
    [[ -z "$cidr" ]] && continue
    iptables -t mangle -A XRAY_GATEWAY_UDP -d "$cidr" -j RETURN
    iptables -t nat    -A XRAY_GATEWAY_TCP -d "$cidr" -j RETURN
  done < <(build_bypass_list)

  iptables -t mangle -A XRAY_GATEWAY_UDP -p udp -j TPROXY --on-port "$TPROXY_PORT" --tproxy-mark "$PROXY_MARK/$PROXY_MARK"
  iptables -t nat    -A XRAY_GATEWAY_TCP -p tcp -j REDIRECT --to-ports "$REDIRECT_PORT"

  while read -r src; do
    [[ -z "$src" ]] && continue
    append_rule mangle PREROUTING -s "$src" -p udp -j XRAY_GATEWAY_UDP
    append_rule nat    PREROUTING -s "$src" -p tcp -j XRAY_GATEWAY_TCP
  done < <(build_source_subnets)

  while read -r iface; do
    [[ -z "$iface" ]] && continue
    append_rule mangle PREROUTING -i "$iface" -p udp -j XRAY_GATEWAY_UDP
    append_rule nat    PREROUTING -i "$iface" -p tcp -j XRAY_GATEWAY_TCP
  done < <(build_source_ifaces)

  echo "Applied iptables hooks"
}

remove_iptables() {
  local src iface
  while read -r src; do
    [[ -z "$src" ]] && continue
    iptables -t mangle -D PREROUTING -s "$src" -p udp -j XRAY_GATEWAY_UDP 2>/dev/null || true
    iptables -t nat    -D PREROUTING -s "$src" -p tcp -j XRAY_GATEWAY_TCP 2>/dev/null || true
  done < <(build_source_subnets)

  while read -r iface; do
    [[ -z "$iface" ]] && continue
    iptables -t mangle -D PREROUTING -i "$iface" -p udp -j XRAY_GATEWAY_UDP 2>/dev/null || true
    iptables -t nat    -D PREROUTING -i "$iface" -p tcp -j XRAY_GATEWAY_TCP 2>/dev/null || true
  done < <(build_source_ifaces)

  iptables -t mangle -F XRAY_GATEWAY_UDP 2>/dev/null || true
  iptables -t nat    -F XRAY_GATEWAY_TCP 2>/dev/null || true
  iptables -t mangle -X XRAY_GATEWAY_UDP 2>/dev/null || true
  iptables -t nat    -X XRAY_GATEWAY_TCP 2>/dev/null || true
  echo "Removed iptables hooks"
}

install_service() {
  install -m 0644 xray-policy-routing.service /etc/systemd/system/xray-policy-routing.service
  systemctl daemon-reload
  systemctl enable xray-policy-routing.service >/dev/null
  echo "Installed and enabled xray-policy-routing.service"
}

start_stack() {
  docker compose up -d
}

save_iptables_if_available() {
  if command -v netfilter-persistent >/dev/null 2>&1; then
    netfilter-persistent save >/dev/null || true
    echo "Saved iptables via netfilter-persistent"
  fi
}

need_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    echo "Please run as root: sudo ./setup.sh $ACTION" >&2
    exit 1
  fi
}

case "$ACTION" in
  render)
    render_config
    ;;
  apply)
    need_root
    render_config
    write_sysctl_conf
    ensure_ip_rule_and_route
    apply_iptables
    save_iptables_if_available
    ;;
  install)
    need_root
    render_config
    write_sysctl_conf
    ensure_ip_rule_and_route
    apply_iptables
    install_service
    start_stack
    save_iptables_if_available
    ;;
  remove)
    need_root
    remove_iptables
    ip -4 rule del fwmark "$PROXY_MARK" lookup "$ROUTE_TABLE" priority 32765 2>/dev/null || true
    ip -4 route flush table "$ROUTE_TABLE" 2>/dev/null || true
    echo "Removed policy routing"
    ;;
  up)
    need_root
    start_stack
    ;;
  *)
    echo "Usage: $0 {install|apply|render|up|remove}" >&2
    exit 1
    ;;
esac
