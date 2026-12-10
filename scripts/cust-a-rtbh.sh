#!/usr/bin/env bash
# CUST-A remote-triggered blackhole (RTBH) scenarios.
#
# cust-a-r1 tags a route with 64514:666 (BLACKHOLE) toward tsp-a-r3.
# tsp-a-r3 CUSTOMER-IN seq 100 accepts it for space inside 100.64.21.0/24,
# sets no-export and next-hop 192.0.2.1 (Null0 on every TSP-A router).
#
# usage: cust-a-rtbh.sh <prefix|network|host> <on|off>
#        cust-a-rtbh.sh status
#
#   prefix   100.64.21.0/24   CUST-A's whole allocation
#   network  100.64.21.0/29   PINK's subnet
#   host     100.64.21.2/32   PINK's host
set -euo pipefail

CLAB=${CLAB:-clab-frr-bgp}
CUST=$CLAB-cust-a-r1
TSP=$CLAB-tsp-a-r3
TSP_NEIGHBORS=(100.64.16.9 100.64.16.17)

vtysh() { docker exec "$1" vtysh "${@:2}"; }

# Run a list of config lines inside "configure terminal" on cust-a-r1.
apply() {
  local args=(-c "configure terminal")
  local line
  for line in "$@"; do args+=(-c "$line"); done
  args+=(-c "end")
  vtysh "$CUST" "${args[@]}"
  # Push the change now instead of waiting for the route-map delay timer.
  for n in "${TSP_NEIGHBORS[@]}"; do
    vtysh "$CUST" -c "clear bgp ipv4 unicast $n soft out"
  done
}

# TSP-A-OUT seq 99 is shared by the network and host scenarios.
seq99_target() {
  vtysh "$CUST" -c "show running-config" |
    awk '/^route-map TSP-A-OUT permit 99/{f=1;next} f&&/match ip address prefix-list/{print $NF;exit} /^exit/{f=0}'
}

require_seq99_free() {
  local want=$1 cur
  cur=$(seq99_target)
  if [[ -n $cur && $cur != "$want" ]]; then
    echo "TSP-A-OUT seq 99 is already in use by $cur; turn that scenario off first." >&2
    exit 1
  fi
}

show() {
  local pfx=$1
  sleep 2
  echo "== cust-a-r1: advertised to tsp-a-r3 ($pfx)"
  vtysh "$CUST" -c "show bgp ipv4 unicast neighbors ${TSP_NEIGHBORS[0]} advertised-routes" |
    grep -E "Network|${pfx%/*}" || true
  echo "== tsp-a-r3: show bgp ipv4 unicast $pfx"
  vtysh "$TSP" -c "show bgp ipv4 unicast $pfx" || true
}

scenario=${1:-}
action=${2:-}

case "$scenario/$action" in
  prefix/on)
    apply \
      "route-map TSP-A-OUT permit 10" \
      " set community 64514:666" \
      "exit"
    show 100.64.21.0/24
    ;;
  prefix/off)
    apply \
      "route-map TSP-A-OUT permit 10" \
      " no set community" \
      "exit"
    show 100.64.21.0/24
    ;;
  network/on)
    require_seq99_free DOS-TARGET-NETWORK
    apply \
      "router bgp 64515" \
      " address-family ipv4 unicast" \
      "  network 100.64.21.0/29" \
      " exit-address-family" \
      "exit" \
      "ip prefix-list DOS-TARGET-NETWORK seq 5 permit 100.64.21.0/29" \
      "route-map TSP-A-OUT permit 99" \
      " match ip address prefix-list DOS-TARGET-NETWORK" \
      " set community 64514:666" \
      "exit"
    show 100.64.21.0/29
    ;;
  network/off)
    apply \
      "router bgp 64515" \
      " address-family ipv4 unicast" \
      "  no network 100.64.21.0/29" \
      " exit-address-family" \
      "exit" \
      "no route-map TSP-A-OUT permit 99" \
      "no ip prefix-list DOS-TARGET-NETWORK"
    show 100.64.21.0/29
    ;;
  host/on)
    require_seq99_free DOS-TARGET-HOST
    # 100.64.21.2/32 has no RIB route; without this the network statement is never advertised.
    apply \
      "router bgp 64515" \
      " no bgp network import-check" \
      " address-family ipv4 unicast" \
      "  network 100.64.21.2/32" \
      " exit-address-family" \
      "exit" \
      "ip prefix-list DOS-TARGET-HOST seq 5 permit 100.64.21.2/32" \
      "route-map TSP-A-OUT permit 99" \
      " match ip address prefix-list DOS-TARGET-HOST" \
      " set community 64514:666" \
      "exit"
    show 100.64.21.2/32
    ;;
  host/off)
    apply \
      "router bgp 64515" \
      " address-family ipv4 unicast" \
      "  no network 100.64.21.2/32" \
      " exit-address-family" \
      "exit" \
      "no route-map TSP-A-OUT permit 99" \
      "no ip prefix-list DOS-TARGET-HOST"
    show 100.64.21.2/32
    ;;
  status/)
    echo "== cust-a-r1: TSP-A-OUT"
    vtysh "$CUST" -c "show running-config" | sed -n '/^route-map TSP-A-OUT/,/^exit/p'
    echo "== cust-a-r1: advertised to tsp-a-r3"
    vtysh "$CUST" -c "show bgp ipv4 unicast neighbors ${TSP_NEIGHBORS[0]} advertised-routes"
    echo "== tsp-a-r3: routes with next-hop 192.0.2.1"
    vtysh "$TSP" -c "show bgp ipv4 unicast" | grep -E "Network|192\.0\.2\.1" || true
    ;;
  *)
    sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
    ;;
esac
