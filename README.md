# clab-frr-bgp-peering

Containerlab topology of a small multi-AS internet: two peering ISPs, a
transit service provider (TSP-A) with a route-reflector core that is
multihomed to both ISPs, and a dual-homed downstream customer. Built on
FRR 10.6.1, with a Promtail/Loki/Grafana logging stack, a BMP → Kafka →
ClickHouse telemetry pipeline, and sFlow-based DDoS detection/mitigation
(`hsflowd` → `sflow/ddos-protect`, injecting RTBH/FlowSpec into TSP-A over
BGP).

## Topology

```mermaid
graph LR
    red((red)) --- isp-a-r1
    isp-a-r1((isp-a-r1<br/>AS 64512)) --- isp-b-r1((isp-b-r1<br/>AS 64513))
    isp-b-r1 --- blue((blue))
    isp-a-r1 --- tsp-a-r1((tsp-a-r1<br/>AS 64514))
    isp-b-r1 --- tsp-a-r2((tsp-a-r2<br/>AS 64514))
    tsp-a-r1 --- tsp-a-r2
    tsp-a-r1 --- tsp-a-r3((tsp-a-r3<br/>AS 64514))
    tsp-a-r2 --- tsp-a-r3
    tsp-a-r3 --- green((green))
    tsp-a-r3 === cust-a-r1((cust-a-r1<br/>AS 64515))
    cust-a-r1 --- pink((pink))
```

- `cust-a-r1` ↔ `tsp-a-r3` (`===`) is two physical links:
  `tsp-a-r3 eth4` ↔ `cust-a-r1 eth1` and `tsp-a-r3 eth5` ↔ `cust-a-r1 eth3`.
- `red`, `blue`, `green` and `pink` are end hosts with a static address and a
  default route toward their upstream router.
- All nodes share the management bridge `br-frr-bgp` (`172.16.1.0/24`). The
  monitoring nodes (`grafana`, `promtail`, `loki`), the DDoS `controller` and
  the BMP pipeline (`kafka`, `kafka-ui`, `gobmp`, `clickhouse`) attach only to
  that bridge. `controller` holds iBGP sessions to `tsp-a-r1`/`tsp-a-r2` over
  it (see [DDoS mitigation](#ddos-mitigation-sflow--ddos-protect)), and the
  TSP-A routers stream BMP to `gobmp` over it.

## Node / AS inventory

| Node | Role | AS | Loopback (router-id) | Daemons |
|---|---|---|---|---|
| `isp-a-r1` | ISP-A edge router | 64512 | 192.168.1.1 | bgpd |
| `isp-b-r1` | ISP-B edge router | 64513 | 192.168.2.1 | bgpd |
| `tsp-a-r1` | TSP-A route reflector, ASBR to ISP-A | 64514 | 192.168.3.1 | bgpd (`-M bmp`), isisd, hsflowd |
| `tsp-a-r2` | TSP-A route reflector, ASBR to ISP-B | 64514 | 192.168.3.2 | bgpd (`-M bmp`), isisd, hsflowd |
| `tsp-a-r3` | TSP-A customer-facing PE (RR client) | 64514 | 192.168.3.3 | bgpd (`-M bmp`), isisd, hsflowd |
| `cust-a-r1` | CUST-A dual-homed customer edge | 64515 | 192.168.4.1 | bgpd |
| `red` | ISP-A customer host | — | — | — |
| `blue` | ISP-B customer host | — | — | — |
| `green` | TSP-A customer host | — | — | — |
| `pink` | CUST-A host | — | — | — |

## IP addressing

**Management** (`br-frr-bgp`, `172.16.1.0/24`):

| Node | Mgmt IP | Image | Host ports |
|---|---|---|---|
| `isp-a-r1`, `isp-b-r1` | .2, .3 | `quay.io/frrouting/frr:10.6.1` | |
| `tsp-a-r1`, `tsp-a-r2`, `tsp-a-r3` | .4, .5, .6 | `frr-hsflowd:10.6.1` (built from `hsflowd.Dockerfile`) | |
| `cust-a-r1` | .7 | `quay.io/frrouting/frr:10.6.1` | |
| `red` | .10 | `sflow/clab-iperf3:latest` | |
| `blue`, `green`, `pink` | .11, .12, .13 | `wbitt/network-multitool:alpine-extra` | |
| `grafana` | .20 | `grafana/grafana:12.0.2` | 3000 |
| `promtail`, `loki` | .21, .22 | `grafana/promtail:3.5.2`, `grafana/loki:3.5.2` | |
| `controller` | .23 | `sflow/ddos-protect:latest` | 8008 |
| `kafka` | .30 | `apache/kafka-native:3.9.0` | 9092 |
| `kafka-ui` | .31 | `ghcr.io/kafbat/kafka-ui:v1.5.0` | 9000 |
| `gobmp` | .32 | `sbezverk/gobmp` (pinned by digest) | |
| `clickhouse` | .33 | `clickhouse/clickhouse-server:24.8` | 8123, 9001 |

**Point-to-point links** (`10.10.1.0/24`, split into /30s):

| Link | A side | B side |
|---|---|---|
| ISP-A ↔ ISP-B peering | `isp-a-r1 eth2` 10.10.1.1/30 | `isp-b-r1 eth2` 10.10.1.2/30 |
| ISP-A ↔ TSP-A transit | `isp-a-r1 eth3` 10.10.1.5/30 | `tsp-a-r1 eth1` 10.10.1.6/30 |
| ISP-B ↔ TSP-A transit | `isp-b-r1 eth3` 10.10.1.9/30 | `tsp-a-r2 eth1` 10.10.1.10/30 |
| TSP-A core r1 ↔ r2 (IS-IS) | `tsp-a-r1 eth2` 10.10.1.13/30 | `tsp-a-r2 eth2` 10.10.1.14/30 |
| TSP-A core r1 ↔ r3 (IS-IS) | `tsp-a-r1 eth3` 10.10.1.17/30 | `tsp-a-r3 eth1` 10.10.1.18/30 |
| TSP-A core r2 ↔ r3 (IS-IS) | `tsp-a-r2 eth3` 10.10.1.21/30 | `tsp-a-r3 eth2` 10.10.1.22/30 |

**Access links** (`100.64.0.0/10` is the lab's public address space):

| Link | Upstream | Downstream |
|---|---|---|
| ISP-A ↔ red | `isp-a-r1 eth1` 100.64.1.1/29 | `red eth1` 100.64.1.2/29 |
| ISP-B ↔ blue | `isp-b-r1 eth1` 100.64.8.1/29 | `blue eth1` 100.64.8.2/29 |
| TSP-A ↔ green | `tsp-a-r3 eth3` 100.64.16.1/29 | `green eth1` 100.64.16.2/29 |
| TSP-A ↔ cust-a-r1 (link 1) | `tsp-a-r3 eth4` 100.64.16.9/29 | `cust-a-r1 eth1` 100.64.16.10/29 |
| TSP-A ↔ cust-a-r1 (link 2) | `tsp-a-r3 eth5` 100.64.16.17/29 | `cust-a-r1 eth3` 100.64.16.18/29 |
| cust-a-r1 ↔ pink | `cust-a-r1 eth2` 100.64.21.1/29 | `pink eth1` 100.64.21.2/29 |

**Prefix blocks**:

| AS | Originated in BGP | How | Customer sub-allocation (static route) |
|---|---|---|---|
| ISP-A (64512) | 100.64.0.0/22, 100.64.4.0/22 | `network` + Null0 statics | 100.64.4.0/24 → red (via 100.64.1.2), covered by the /22 |
| ISP-B (64513) | 100.64.8.0/22, 100.64.12.0/22 | `network` + Null0 statics | 100.64.12.0/24 → blue (via 100.64.8.2), covered by the /22 |
| TSP-A (64514) | 100.64.16.0/22, 100.64.20.0/22 | `redistribute static route-map BGP-REDIST-STATIC` on r1 and r2 (Null0 statics) | 100.64.20.0/24 → green (via 100.64.16.2), redistributed by `tsp-a-r3` |
| CUST-A (64515) | 100.64.21.0/24 | `network` + Null0 static on `cust-a-r1` | pink's subnet; sub-allocated from TSP-A's 100.64.20.0/22 |

**`192.0.2.1/32 → Null0`** is a static route on `isp-a-r1`, `isp-b-r1`,
`tsp-a-r1`, `tsp-a-r2` and `tsp-a-r3`. TSP-A uses it as a discard next hop
in three places:
- `PE-CLIENTS-OUT` (r1/r2 → r3) sets it as the next hop of TSP-A's owned
  /22s. `tsp-a-r3` therefore discards traffic for owned space that it has
  no more-specific route for.
- `CUSTOMER-IN` on `tsp-a-r3` sets it on customer-signaled blackhole
  routes (see [RTBH](#customer-signaled-blackholing-rtbh)).
- `controller` uses it as the next hop of its RTBH routes.

## Router baseline

Every FRR router has:
- `frr defaults traditional`.
- Logging to syslog and to `/etc/frr/logs/<hostname>.log` (informational, millisecond timestamps).
- `debug bgp neighbor-events`.
- `no bgp default ipv4-unicast`, with each neighbor explicitly activated under `address-family ipv4 unicast`.
- `soft-reconfiguration inbound` on every neighbor.

The ISP and TSP-A routers have `no bgp network import-check` and the
same `RFC5735` prefix-list:
- `0.0.0.0/8`, `10.0.0.0/8`, `127.0.0.0/8`, `169.254.0.0/16`, `172.16.0.0/12`
- `192.0.0.0/24`, `192.0.0.0/29`, `192.0.0.8/32`, `192.0.0.170/32`, `192.0.2.0/24`
- `192.168.0.0/16`, `198.18.0.0/15`, `198.51.100.0/24`, `203.0.113.0/24`
- `224.0.0.0/4`, `240.0.0.0/4`, `255.255.255.255/32`

All entries except the `/32` host routes use `le 32`.

The edge filters share three more lists:
- `INVALID-ROUTES`: `0.0.0.0/0 ge 25`, prefixes longer than /24.
- `DEFAULT`: `0.0.0.0/0`.
- `VALID-ROUTES`: `0.0.0.0/0 le 24`.

## BGP design

![topology](images/topology.png)

### ISP-A / ISP-B (AS 64512 / 64513)

`isp-a-r1` and `isp-b-r1` have mirrored configurations. Each has:
- One customer access interface, with a static route for the customer's /24 toward the host.
- An eBGP peering with the other ISP: MD5 password `PEER`, `ttl-security hops 1`.
- An eBGP session to TSP-A (ISP-A ↔ `tsp-a-r1`, ISP-B ↔ `tsp-a-r2`): MD5 password `TRANSIT`, `ttl-security hops 1`.

Each ISP carries TSP-A's two /22s in its `<ISP>-CUSTOMERS` prefix-list
(`100.64.16.0/22`, `100.64.20.0/22`).

Policy, per session:

| Session | Direction | Route-map | Behavior |
|---|---|---|---|
| ISP ↔ ISP | out | `ISP-PEER-OUT` | deny RFC5735, deny longer than /24, deny default; permit `<own>-ROUTES` (own /22s) and `<own>-CUSTOMERS` (TSP-A /22s); deny rest |
| ISP ↔ ISP | in | `<PEER>-PEER-IN` | deny RFC5735, deny longer than /24, deny default, deny own /22s; permit the peer's `-ROUTES` and `-CUSTOMERS`; deny rest |
| ISP → TSP-A | out | `PERMIT_ALL` | full table |
| ISP ← TSP-A | in | `TSP-A-TRANSIT-IN` | deny RFC5735, deny longer than /24, deny default; permit `TSP-A-ROUTES` (`100.64.16.0/22 le 24`, `100.64.20.0/22 le 24`); deny rest |

### TSP-A (AS 64514): route-reflector core

**IGP**:
- IS-IS `1`, level-2-only, NETs `49.0001.1921.6803.000{1,2,3}.00`.
- IS-IS interfaces:
  - Loopbacks: all three routers.
  - Core links, `isis network point-to-point` + `isis hello padding during-adjacency-formation`: r1 eth2/eth3, r2 eth2/eth3, r3 eth1/eth2.
  - Passive: loopbacks, plus `tsp-a-r3` eth3/eth4/eth5. This advertises green's and CUST-A's access subnets.
- The ISP-facing interfaces (r1 eth1, r2 eth1) are outside IS-IS. The RRs set `next-hop-self` toward each other, so ISP-learned routes cross the core with a loopback next hop.

**iBGP**:
- `tsp-a-r1` and `tsp-a-r2` are route reflectors sharing `bgp cluster-id 1.1.1.1`.
  - They peer with each other through the `BORDER-PEER` peer-group: non-client, `update-source` loopback, `next-hop-self`, `PERMIT_ALL` in/out.
  - Each holds the eBGP session to its ISP: r1 → ISP-A `10.10.1.5`, r2 → ISP-B `10.10.1.9`.
- `tsp-a-r3` is a client of both RRs.
  - On r1/r2 it's in the `PE-CLIENT` peer-group: `route-reflector-client`, `next-hop-self`, `update-source` loopback, `PERMIT_ALL` in, `PE-CLIENTS-OUT` out.
  - On r3, the RRs are in the `TSP-SERVER` peer-group: `update-source` loopback, `PERMIT_ALL` in/out.

**Origination**:
- `tsp-a-r1`/`tsp-a-r2` use `redistribute static route-map BGP-REDIST-STATIC`. It permits `TSP-A-ROUTES` (the two /22s), sets `64514:100` and `origin igp`, and denies the rest.
- `tsp-a-r3` uses `redistribute static route-map CUSTOMER-STATIC`. It permits `100.64.20.0/24`, sets `64514:10` and `origin igp`, and denies the rest.

**Community scheme** (`bgp community alias` on all three TSP-A routers):

| Community | Alias | Set by |
|---|---|---|
| `64514:100` | OWNED-PREFIXES | `BGP-REDIST-STATIC`; `ISP-A-OUT`/`ISP-B-OUT` on everything advertised to the ISPs |
| `64514:999` | INTERNET-LEARNED-PREFIXES | `ISP-A-IN`/`ISP-B-IN`; matched by community-list `INTERNET-LEARNED` on r1/r2 |
| `64514:11` | CUSTOMER-LEARNED-PREFIXES | `CUSTOMER-IN` on `tsp-a-r3` |
| `64514:10` | CUSTOMER-REDIST-STATIC-PREFIXES | `CUSTOMER-STATIC` on `tsp-a-r3` |
| `64514:666` | BLACKHOLE | the customer; matched by community-list `BLACKHOLE` on `tsp-a-r3` |

**ISP edge policy** (r1 ↔ ISP-A, r2 ↔ ISP-B). Routes learned from one ISP carry `64514:999`, and `ISP-*-OUT` seq 40 drops them, so TSP-A advertises only its own and its customers' routes to each ISP:

| Direction | Route-map | Sequence |
|---|---|---|
| in | `ISP-A-IN` / `ISP-B-IN` | 10 deny RFC5735 · 20 deny longer than /24 · 30 deny default · 40 deny `TSP-A-ROUTES` · 100 permit `VALID-ROUTES`, set `64514:999` additive, `local-preference 90`, `metric 4294967294` · 300 deny |
| out | `ISP-A-OUT` / `ISP-B-OUT` | 10 deny RFC5735 · 20 deny longer than /24 · 30 deny default · 40 deny community-list `INTERNET-LEARNED` · 100 permit `TSP-A-ROUTES`, set `64514:100` additive · 110 permit `VALID-ROUTES`, set `64514:100` additive · 300 deny |

**BMP**:
- `tsp-a-r1`, `tsp-a-r2` and `tsp-a-r3` each have `bmp targets GOBMP`:
  - `bmp monitor ipv4 unicast pre-policy`
  - `bmp monitor ipv4 unicast post-policy`
  - `bmp monitor ipv4 unicast loc-rib`
  - `bmp connect 172.16.1.32 port 5000 min-retry 100 max-retry 720000 source-interface eth0`
- Pre-policy monitoring uses the Adj-RIB-In that `soft-reconfiguration inbound` retains.

### CUST-A (AS 64515): dual-homed customer

`cust-a-r1` runs eBGP to `tsp-a-r3` over both links (`100.64.16.9`,
`100.64.16.17`):
- Outbound on both sessions: `TSP-A-OUT`. It permits `CUSTOMER-ASSIGNMENTS` (`100.64.21.0/24`) and denies the rest, so both links advertise the same prefix.
- Inbound on both sessions: `PERMIT_ALL`.
- `no bgp network import-check`, so a `network` statement is advertised without a matching RIB route (used by the `/32` RTBH scenario).

On `tsp-a-r3`, both customer sessions are in the `NO-ROUTES-DEFAULT`
peer-group:
- `default-originate`.
- Outbound route-map `DENY_ALL`, so the customer receives only the originated default.
- `next-hop-self`.
- `maximum-prefix 100 80`.
- Inbound route-map `CUSTOMER-IN`:
  - 10 deny RFC5735
  - 20 deny default
  - 100 permit community-list `BLACKHOLE` + prefix-list `CUST-A-ASSIGNMENTS` (see below)
  - 105 deny community-list `BLACKHOLE`
  - 110 permit `VALID-CUST-ROUTES` (`100.64.16.0/22 le 32`, `100.64.20.0/22 le 32`), set `64514:11` additive
  - 120 permit `VALID-ROUTES`, set `64514:11` additive
  - 300 deny

### Customer-signaled blackholing (RTBH)

`tsp-a-r3` defines `bgp community-list standard BLACKHOLE seq 5 permit
64514:666`. `CUSTOMER-IN` seq 100 matches customer routes that carry
`64514:666` and fall inside `CUST-A-ASSIGNMENTS` (`100.64.21.0/24 le 32`,
CUST-A's own space). It then:
- sets `community no-export additive`, which keeps the route inside AS 64514;
- sets `ip next-hop 192.0.2.1`.

The route is reflected to `tsp-a-r1`/`tsp-a-r2` and resolves to Null0 on
all three TSP-A routers. `CUSTOMER-IN` seq 105 rejects a `64514:666` route
for any other prefix.

`scripts/cust-a-rtbh.sh` applies the CUST-A RTBH scenarios on `cust-a-r1`
through `vtysh`:

| Target | Blackholed | Change on `cust-a-r1` |
|---|---|---|
| `make rtbh-prefix-on` / `-off` | `100.64.21.0/24` (CUST-A allocation) | `TSP-A-OUT` seq 10 `set community 64514:666` / `no set community` |
| `make rtbh-network-on` / `-off` | `100.64.21.0/29` (PINK subnet) | `network 100.64.21.0/29`, prefix-list `DOS-TARGET-NETWORK`, `TSP-A-OUT` seq 99 `set community 64514:666` |
| `make rtbh-host-on` / `-off` | `100.64.21.2/32` (PINK host) | `network 100.64.21.2/32`, prefix-list `DOS-TARGET-HOST`, `TSP-A-OUT` seq 99 `set community 64514:666` |
| `make rtbh-status` | | Shows `TSP-A-OUT`, the routes advertised to `tsp-a-r3`, and the `192.0.2.1` routes on `tsp-a-r3` |

The network and host scenarios share `TSP-A-OUT` seq 99, so only one of them
runs at a time. After each change the script soft-clears both sessions
outbound and shows the prefix on `tsp-a-r3`. The changes live in the running
configuration only; a redeploy restores `cust-a-r1/frr.conf`.

### DDoS mitigation (sFlow + `ddos-protect`)

`tsp-a-r1`, `tsp-a-r2` and `tsp-a-r3` run the `frr-hsflowd:10.6.1` image
(built from `hsflowd.Dockerfile`, see `hsflowd-manual-install.md`). Each
binds `<node>/hsflowd.conf` to `/etc/hsflowd.conf` and starts `hsflowd` from
its init script. Every agent is sourced from `eth0`, samples 1-in-100
(`sampling.bps_ratio = 0`, fixed rate), polls counters every 30s, and
exports to `172.16.1.23:6343` (`controller`). Sampled interfaces:

| Router | Sampled interfaces |
|---|---|
| `tsp-a-r1` | eth1 (ISP-A) |
| `tsp-a-r2` | eth1 (ISP-B) |
| `tsp-a-r3` | eth3 (green), eth4, eth5 (cust-a-r1) |

`controller` (`sflow/ddos-protect:latest`, web UI on `8008`) is configured
through the `RTPROP` Java system properties in `lab.yml`:

| Property | Value |
|---|---|
| `ddos_protect.as` | `64514` |
| `ddos_protect.router` | `172.16.1.4,172.16.1.5` (BGP to `tsp-a-r1` and `tsp-a-r2`) |
| `ddos_protect.nexthop` | `192.0.2.1` (RTBH next hop) |
| `ddos_protect.enable.flowspec` | `yes` |
| `ddos_protect.mode` | `automatic` (detect and mitigate without approval) |
| `ddos_protect.group.local` | `100.64.16.0/21` (both TSP-A /22s, including CUST-A's 100.64.21.0/24) |
| `<attack>.threshold` / `.timeout` | `10000` / `2` for every attack type |
| `icmp_flood.action` | `filter` (FlowSpec rule scoped to the victim and attack signature, traffic-rate 0) |
| `udp_amplification.action` | `drop` (RTBH: route to the victim with next hop 192.0.2.1) |
| `ip_flood`, `ip_fragmentation`, `tcp_flood`, `tcp_amplification`, `udp_flood` `.action` | `ignore` (detection only) |

Actions, thresholds and timeouts can be changed in the web UI. Changes made
there are stored by the app and take priority over `RTPROP` on restart.

On `tsp-a-r1` and `tsp-a-r2`, `neighbor 172.16.1.23` (description
`SFLOW-RT-BGP`) is iBGP on port `1179`, with `update-source` set to the
router's mgmt IP (`172.16.1.4` / `172.16.1.5`). It is activated in two
address families:
- `ipv4 unicast`: `PERMIT_ALL` in, `DENY_ALL` out. RTBH routes arrive here and are reflected to `tsp-a-r3` over `PE-CLIENT`.
- `ipv4 flowspec`: `PERMIT_ALL` in, `DENY_ALL` out, `route-reflector-client`. `BORDER-PEER` is also activated in `ipv4 flowspec` (`PERMIT_ALL` in/out), so FlowSpec rules received on one RR are reflected to the other.

**Simulating an attack**: `red` (ISP-A's customer) floods `green`
(`100.64.16.2`) with DNS-sourced UDP. The traffic enters TSP-A on
`tsp-a-r1 eth1` and is sampled there.
```
docker exec -it clab-frr-bgp-red hping3 --flood --udp -a 198.51.100.1 -k -s 53 100.64.16.2
```
- `--flood`: send as fast as possible, without printing per-packet output.
- `--udp`: UDP mode.
- `-a 198.51.100.1`: spoofed source (RFC 5737 TEST-NET-2). It plays the role of reflected DNS responses arriving at the victim.
- `-k -s 53`: fixed source port 53. `udp_amplification` keys on the UDP *source* port, which places this traffic in that attack type.
- `100.64.16.2`: the target, `green`.

With `udp_amplification=drop`, sustained traffic above `10000` triggers an
RTBH route for `100.64.16.2/32`. It appears in the `controller` UI and as a
`192.0.2.1`-next-hop route on all three TSP-A routers. The route stays for
at least `udp_amplification.timeout` (2) minutes. After that, it's
withdrawn once the attack stops.

## Bootstrap scripts (`*.sh`)

Every FRR node runs `<node>/<node>.sh` via `exec:` in `lab.yml`:
- Creates `/etc/frr/logs` (owner `frr:frr`, mode 0775).
- Deletes the Docker-assigned default route. Data-plane routing comes from static, IS-IS and BGP routes only.
- On `tsp-a-r1`, `tsp-a-r2` and `tsp-a-r3`, starts `hsflowd` (it daemonizes itself).

End hosts:

| Host | Configured by | `eth1` | Default route | `service0` (dummy) |
|---|---|---|---|---|
| `red` | inline `exec:` in `lab.yml` | 100.64.1.2/29 | 100.64.1.1 | 100.64.4.1/24 |
| `blue` | `customers/blue.sh` | 100.64.8.2/29 | 100.64.8.1 | 100.64.12.1/24 |
| `green` | `customers/green.sh` | 100.64.16.2/29 | 100.64.16.1 | 100.64.20.1/24 |
| `pink` | `customers/pink.sh` | 100.64.21.2/29 | 100.64.21.1 | — |

`service0` holds each host's customer /24, which the upstream router's
static route points to.

## Observability stack

**Logging**:
- Every FRR node binds the shared `logs` directory to `/etc/frr/logs`.
- `promtail` tails it (`promtail/promtail-config.yml`) and ships to `loki` (`loki/loki-config.yml`).
- `grafana` (port `3000`, `admin`/`bgplab`) is provisioned with two datasources with pinned uids: Loki `P8E80F9AEF21F6940` (default) and ClickHouse `clickhouse`. It has two dashboards:
  - "Network Logs" (`network.json`, Loki).
  - "BGP Peering — BMP" (`bgp-bmp.json`, ClickHouse).

**BMP pipeline**:
- `tsp-a-r1/r2/r3` → `gobmp` (`172.16.1.32:5000`) → `kafka` (`172.16.1.30`, KRaft single node; `9092` for the host, `9093` for lab containers) → `clickhouse` (`172.16.1.33`, schema from `bmp/clickhouse-init.sql`) → Grafana.
- `kafka-ui` (`:9000`), `gobmp` and `clickhouse` start once Kafka's healthcheck passes.
- The "BGP Peering — BMP" dashboard checks sessions against `bmp.session_expect` and Loc-RIB contents against the policy intent in `bmp.prefix_expect`. It also shows inbound-policy filtering (pre vs post policy), leaked routes, active RTBH and churn.
- See `bmp/README.md` for the schema.

**sFlow**: `hsflowd` on the TSP-A routers → `controller`, as described in
[DDoS mitigation](#ddos-mitigation-sflow--ddos-protect).

## Running the lab

Build the TSP-A image once, then deploy:
```bash
docker build -f hsflowd.Dockerfile -t frr-hsflowd:10.6.1 .
make all
```

| Target | Action |
|---|---|
| `make all` / `make lab` | deploy `lab.yml` (log in `setup.log`) |
| `make clean` | destroy the lab |
| `make inspect` | `clab inspect` |
| `make isp-a-r1` … `make cust-a-r1` | `vtysh` on that router |
| `make red` / `blue` / `green` / `pink` | shell on that host |
| `make bmp` | BMP session state on the three TSP-A routers |
| `make ch` | `clickhouse-client` on database `bmp` |
| `make kafka-ui` | print the Kafka UI / Grafana URLs |

Nodes are named `clab-frr-bgp-<node>`. Containerlab writes
`clab-frr-bgp/ansible-inventory.yml` and `nornir-simple-inventory.yml` for
automation against the management addresses.

Web UIs:

| UI | URL |
|---|---|
| Grafana (`admin`/`bgplab`) | `http://localhost:3000` |
| ddos-protect | `http://localhost:8008` |
| Kafka UI | `http://localhost:9000` |
