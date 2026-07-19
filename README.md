# clab-frr-bgp-peering

Containerlab topology modeling a small multi-AS internet: two peering ISPs, a
transit provider (TSP) with a route-reflector core, and a dual-homed
downstream customer. Built on FRR 10.6.1, with a Promtail/Loki/Grafana
logging stack, an optional BMP → Kafka → ClickHouse telemetry pipeline, and
sFlow-based DDoS detection/mitigation (`hsflowd` → `sflow/ddos-protect`,
injecting RTBH/FlowSpec back into TSP-A over BGP).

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

- `cust-a-r1` ↔ `tsp-a-r3` are drawn as single
  edges above but are each **dual links** in `lab.yml` (`cust-a-r1` has two
  physical connections to `tsp-a-r3`, via `eth1`/`eth4` and `eth3`/`eth5`).
- `blue`, `green`, `pink` are `wbitt/network-multitool` hosts, not FRR
  routers — they don't speak BGP, they just have a static address and a
  default route. `red` is the same role but runs `sflow/clab-iperf3:latest`
  instead (its bootstrap commands are inlined directly in `lab.yml`'s
  `exec:` rather than a bound `.sh` file — same addressing as the other
  three, just relocated).
- `grafana`, `promtail`, `loki` attach to the same management/data bridge
  (`br-frr-bgp`) but have no routing-plane links; they consume `/etc/frr/logs`
  from a shared bind volume. `controller` (the sFlow-RT `ddos-protect` app)
  is also mgmt-network-only, but unlike the logging stack it *does* speak a
  routing protocol — it holds iBGP sessions to `tsp-a-r1`/`tsp-a-r2` over
  that same mgmt bridge (see [DDoS mitigation](#ddos-mitigation-sflow--ddos-protect)).

## Node / AS inventory

| Node | Role | AS | Loopback (router-id) | `bgpd` | `isisd` |
|---|---|---|---|---|---|
| `isp-a-r1` | ISP-A edge router | 64512 | 192.168.1.1 | yes | no |
| `isp-b-r1` | ISP-B edge router | 64513 | 192.168.2.1 | yes | no |
| `tsp-a-r1` | TSP-A route-reflector / ASBR to ISP-A | 64514 | 192.168.3.1 | yes | yes |
| `tsp-a-r2` | TSP-A route-reflector / ASBR to ISP-B | 64514 | 192.168.3.2 | yes | yes |
| `tsp-a-r3` | TSP-A customer-facing PE (RR client) | 64514 | 192.168.3.3 | yes | yes |
| `cust-a-r1` | TSP-A dual-homed customer edge | 64515 | 192.168.4.1 | yes | no |
| `red` | ISP-A customer host | — | — | — | — |
| `blue` | ISP-B customer host | — | — | — | — |
| `green` | TSP-A customer host (non-BGP) | — | — | — | — |
| `pink` | cust-a-r1 customer host | — | — | — | — |

## IP addressing

**Underlay point-to-point links** (`10.10.1.0/24`, split into /30s):

| Link | A side | B side |
|---|---|---|
| ISP-A ↔ ISP-B peering | `isp-a-r1 eth2` 10.10.1.1/30 | `isp-b-r1 eth2` 10.10.1.2/30 |
| ISP-A ↔ TSP-A transit | `isp-a-r1 eth3` 10.10.1.5/30 | `tsp-a-r1 eth1` 10.10.1.6/30 |
| TSP-A core (r1↔r2, IS-IS) | `tsp-a-r1 eth2` 10.10.1.13/30 | `tsp-a-r2 eth2` 10.10.1.14/30 |
| TSP-A core (r1↔r3, IS-IS) | `tsp-a-r1 eth3` 10.10.1.17/30 | `tsp-a-r3 eth1` 10.10.1.18/30 |
| TSP-A core (r2↔r3, IS-IS) | `tsp-a-r2 eth3` 10.10.1.21/30 | `tsp-a-r3 eth2` 10.10.1.22/30 |
| ISP-B ↔ TSP-A transit | `isp-b-r1 eth3` 10.10.1.9/30 | `tsp-a-r2 eth1` 10.10.1.10/30 |

**Customer-facing access links** (`100.64.0.0/10` used as lab "public" space):

| Link | Upstream | Downstream |
|---|---|---|
| ISP-A ↔ red | `isp-a-r1 eth1` 100.64.1.1/29 | `red eth1` 100.64.1.2/29 |
| ISP-B ↔ blue | `isp-b-r1 eth1` 100.64.8.1/29 | `blue eth1` 100.64.8.2/29 |
| TSP-A ↔ green | `tsp-a-r3 eth3` 100.64.16.1/29 | `green eth1` 100.64.16.2/29 |
| TSP-A ↔ cust-a-r1 (link 1) | `tsp-a-r3 eth4` 100.64.16.9/29 | `cust-a-r1 eth1` 100.64.16.10/29 |
| TSP-A ↔ cust-a-r1 (link 2) | `tsp-a-r3 eth5` 100.64.16.17/29 | `cust-a-r1 eth3` 100.64.16.18/29 |
| cust-a-r1 ↔ pink | `cust-a-r1 eth2` 100.64.21.1/29 | `pink eth1` 100.64.21.2/29 |

**Owned / customer prefix blocks** (originated via BGP `network` statements
or `redistribute static`, all null-routed locally as the aggregate):

| AS | Owned blocks | Customer sub-allocation |
|---|---|---|
| ISP-A (64512) | 100.64.0.0/22, 100.64.4.0/22 | `100.64.4.0/24` → red (static, next-hop 100.64.1.2) |
| ISP-B (64513) | 100.64.8.0/22, 100.64.12.0/22 | `100.64.12.0/24` → blue (static, next-hop 100.64.8.2) |
| TSP-A (64514) | 100.64.16.0/22, 100.64.20.0/22 | `100.64.20.0/24` → green (static, next-hop 100.64.16.2, redistributed with community tagging) |
| CUST-A (64515) | 100.64.21.0/24 (pink) | originated via BGP `network 100.64.21.0/24` on `cust-a-r1` |

**`192.0.2.1/32`** is statically routed to `Null0` on every FRR router
*except* `cust-a-r1` (which has no use for it). It's used purely as an
unreachable next-hop marker for two policies: TSP-A rewrites the next-hop of
its own owned prefixes toward PE clients to this address (`PE-CLIENTS-OUT`
on r1/r2), and `tsp-a-r3` rewrites the next-hop of customer-tagged blackhole
routes to it (see [Blackholing](#blackholing-rtbh)).

## BGP design

![topology](images/topology.png)

### ISP-A / ISP-B (AS 64512 / 64513)

`isp-a-r1` and `isp-b-r1` are structurally identical (mirrored configs):

- One customer-facing multi-access interface (no BGP — just static/default
  routing to the multitool host).
- Direct eBGP peering with the other ISP, MD5 password `PEER`,
  `ttl-security hops 1`.
- eBGP transit peering to TSP-A, MD5 password `TRANSIT`, `ttl-security hops 1`.
- `no bgp default ipv4-unicast` + explicit `address-family ipv4 unicast` /
  `neighbor ... activate` on both sessions.
- `no bgp network import-check` so the `network` statements for the owned
  aggregates work without a matching route in the RIB.
- Outbound to both neighbors: `ISP-PEER-OUT` advertises only the router's own
  aggregate + its customer sub-allocation (deny RFC5735 bogons, deny
  more-specific-than-/24, deny default, then permit `<ISP>-ROUTES` and
  `<ISP>-CUSTOMERS`, explicit deny-all).
- Inbound from the peer ISP: `<PEER>-PEER-IN` filters bogons/long
  prefixes/default and the peer's own re-advertisement of *this* router's
  prefixes, then only accepts the peer's owned + customer prefix-lists.
- Inbound from TSP-A: `TSP-A-TRANSIT-IN` only accepts TSP-A's owned
  `TSP-A-ROUTES` (`100.64.16.0/22`, `100.64.20.0/22`, up to /24) — i.e. no
  full transit table is expected, TSP-A is a stub/regional transit here.
- Outbound to TSP-A: `PERMIT_ALL` (send everything, including the peer ISP's
  prefixes) — TSP-A is trusted as pure transit upstream.

### TSP-A (AS 64514) — route-reflector core

- **Underlay**: IS-IS level-2-only across all three routers'
  core-facing/loopback interfaces (`net 49.0001.1921.6803.000{1,2,3}.00`),
  providing loopback reachability for iBGP. Core links use
  `isis network point-to-point` + hello padding; access-facing interfaces
  (`tsp-a-r3` eth3/eth4/eth5) are `isis passive`.
- **iBGP topology**: `tsp-a-r1` and `tsp-a-r2` are a redundant route-reflector
  pair sharing `bgp cluster-id 1.1.1.1`, peered with each other as
  non-client `BORDER-PEER`s, and each also holds the eBGP session to its
  respective ISP (r1→ISP-A, r2→ISP-B) — i.e. they double as ASBR + RR.
  `tsp-a-r3` is an RR client of both (`PE-CLIENT` on r1/r2 with
  `route-reflector-client` + `next-hop-self`; `TSP-SERVER` on r3's side,
  a plain iBGP session up to its two RRs).
- **Community scheme** (aliased for readability in `bgp community alias`):

  | Community | Alias | Meaning |
  |---|---|---|
  | `64514:100` | OWNED-PREFIXES | TSP-A's own aggregates / redistributed static |
  | `64514:999` | INTERNET-LEARNED-PREFIXES | Learned from an ISP peer (r1/r2 inbound) |
  | `64514:11` | CUSTOMER-LEARNED-PREFIXES | Learned via eBGP from a PE customer (r3 inbound) |
  | `64514:10` | CUSTOMER-REDIST-STATIC-PREFIXES | Customer prefix injected via `redistribute static` |
  | `64514:666` | BLACKHOLE | Customer-signaled RTBH request |

  Routes learned from an ISP (`ISP-A-IN`/`ISP-B-IN` on r1/r2) are tagged
  `64514:999`, demoted to `local-preference 90`, and given the maximum MED
  (`4294967294`) — least-preferred by design. The matching `ISP-A-OUT`/
  `ISP-B-OUT` route-maps explicitly **deny** re-advertising anything carrying
  `64514:999`: this is what stops TSP-A from becoming an accidental transit
  path between ISP-A and ISP-B. Only TSP-A's own routes (`TSP-A-ROUTES`) and
  otherwise-valid prefixes get re-advertised to the ISPs.
- **BMP**: all three TSP-A routers (`tsp-a-r1`, `tsp-a-r2`, `tsp-a-r3`) have
  an identical `bmp targets GOBMP` block — both
  `bmp monitor ipv4 unicast post-policy` and `bmp monitor ipv4 unicast
  loc-rib`, connecting to `bmp-collector:5000` (min-retry 100ms / max-retry
  720000ms, sourced from `eth0`), with `-M bmp` on the corresponding
  `bgpd_options`. The ISP routers and `cust-a-r1` have no BMP config.

### CUST-A (AS 64515) — dual-homed customer

- `cust-a-r1` peers eBGP to both `tsp-a-r3` links (`100.64.16.9` and
  `100.64.16.17`, both remote-as 64514, no MD5 — customer edge is
  unauthenticated in this lab).
- Advertises only `100.64.21.0/24` (the pink subnet) via `TSP-A-OUT`
  (permit `CUSTOMER-ASSIGNMENTS` prefix-list, explicit deny-all) on both
  uplinks — i.e. both links are used for outbound advertisement (no
  primary/backup distinction on the customer side).
- Inbound from TSP-A: `PERMIT_ALL` on both links.

On the TSP-A side, `tsp-a-r3`'s `NO-ROUTES-DEFAULT` peer-group is what shapes
this relationship:
- `default-originate` — the customer gets only a default route, no table.
- `maximum-prefix 100 80` — caps what's accepted from the customer.
- `next-hop-self`.
- Inbound `CUSTOMER-IN`: denies RFC5735/default, accepts blackhole-tagged
  routes (see below), accepts the customer's assigned block
  (`VALID-CUST-ROUTES`: 100.64.16.0/22, 100.64.20.0/22) and other valid
  (≤/24) prefixes, tagging them `64514:11` CUSTOMER-LEARNED-PREFIXES.
- Outbound: `DENY_ALL` — TSP-A never sends its table to this customer, only
  the originated default.

### Customer offered Blackholing (RTBH)

`tsp-a-r3` defines `bgp community-list standard BLACKHOLE seq 5 permit
64514:666`. In `CUSTOMER-IN`, any inbound customer route already carrying
`64514:666` is matched first: it gets `set community no-export additive` and
`set ip next-hop 192.0.2.1` — i.e. the customer can trigger a local
blackhole for one of its own prefixes by tagging it with `64514:666`, and
TSP-A will route it to the null-routed marker address without leaking the
community further (`no-export`).

### DDoS mitigation (sFlow + `ddos-protect`)

`tsp-a-r1`, `tsp-a-r2`, and `tsp-a-r3` run a custom image (`frr-hsflowd:10.6.1`, built from
`hsflowd.Dockerfile` per `hsflowd-manual-install.md`) with `hsflowd.conf`
bound to `/etc/hsflowd.conf` and `hsflowd` started in each of those nodes shell scripts. If we just use `tsp-a-r1` as an example, it samples packets on `eth1` (1-in-100, flat rate —
`sampling.bps_ratio = 0` disables speed-based auto-scaling), polls counters
every 30s, and sends sFlow to `172.16.1.23:6343` — the `controller` node
(`sflow/ddos-protect:latest`, web UI on `8008`).

`controller` is configured entirely through the `RTPROP` Java system
properties in `lab.yml`: AS `64514`, discard next-hop `192.0.2.1` (the same
marker address the static/customer-signaled blackhole policy already uses),
FlowSpec enabled, `mode=automatic` (detect and mitigate without manual
approval), and `group.local=100.64.16.0/21` — which classifies *all* of
TSP-A's owned space as "protected" (both owned `/22`s, which numerically
also covers CUST-A's `100.64.21.0/24` sub-allocation). Every attack type has a `threshold=10000`/`timeout=2`, but
`action` differs per type and picks the mitigation mechanism — `drop`
injects an RTBH route (next-hop `192.0.2.1`), `filter` injects a FlowSpec
rule (RFC 5575) matched to the specific attack signature so only the
offending traffic is dropped, and `ignore` disables mitigation for that type
(detection/counters still run, no route gets pushed). As configured today:
`icmp_flood=filter`, `udp_amplification=drop`, and everything else
(`ip_flood`, `ip_fragmentation`, `tcp_flood`, `tcp_amplification`,
`udp_flood`) is `ignore`. These are just the container's startup defaults —
every action/threshold/timeout can be changed live in the web UI without
redeploying; UI changes persist in the app's own internal store and take
priority over `RTPROP` on a later restart.

`ddos_protect.router=172.16.1.4,172.16.1.5` — `controller` peers with
**both** TSP-A route-reflectors (`tsp-a-r1` and `tsp-a-r2`), not just one,
for redundancy. On each of those two routers, `neighbor 172.16.1.23` (iBGP,
port `1179`) is activated under two address-families:
- `ipv4 unicast` — `route-map PERMIT_ALL in` / `DENY_ALL out`. This is how
  RTBH routes get injected; the router never advertises its table back.
- `ipv4 flowspec` — same `PERMIT_ALL in` / `DENY_ALL out`, but the
  `172.16.1.23` neighbor is also marked `route-reflector-client`. That's
  required, not cosmetic: standard RR rules only reflect a route learned
  from a non-client peer to *clients*, not to other non-client peers, so
  without it a FlowSpec rule injected at `tsp-a-r1` would never reach
  `tsp-a-r2` over `BORDER-PEER`. `BORDER-PEER` is activated
  under `ipv4 flowspec` on both routers as well.

`tsp-a-r3` has no direct BGP session to `controller` — it only receives RTBH routes reflected through its existing `TSP-SERVER` iBGP sessions to `tsp-a-r1`/`tsp-a-r2`.

**Simulating an attack:** `red` (ISP-A's customer) can generate a UDP
amplification flood toward `green` (TSP-A's customer, `100.64.16.2`) —
traffic that transits `tsp-a-r1`, gets sampled, and reaches `controller`:
```
docker exec -it clab-frr-bgp-red hping3 --flood --udp -a 198.51.100.1 -k -s 53 100.64.16.2
```
- `--flood` — send as fast as possible, don't wait for replies or print
  per-packet output.
- `--udp` — send UDP packets (hping3 defaults to TCP).
- `-a 198.51.100.1` (`--spoof`) — spoof the source IP as `198.51.100.1`
  (a TEST-NET-2/RFC 5737 documentation address). This is what makes it an
  *amplification* simulation rather than a plain flood: in a real DNS
  amplification attack, the attacker spoofs the victim's IP when querying
  open resolvers, so the resolvers' (much larger) replies land on the
  victim instead of the attacker. This command plays the role of that
  reply traffic hitting `green` directly, from a spoofed third-party
  address rather than `red`'s own.
- `-k` (`--keep`) — keep the source port fixed instead of hping3's default
  of incrementing it on every packet.
- `-s 53` (`--baseport`) — set that fixed source port to `53` (DNS), so
  every packet looks like it's coming from a DNS server. Combined with
  `-k`, this is the actual attack signature `ddos-protect` keys on:
  `udp_amplification` groups flows by *source* port (`udpsourceport`), not
  destination port, which is what puts this traffic in the amplification
  bucket rather than the plain `udp_flood` one.
- `100.64.16.2` — the target, `green`.

With the defaults above (`udp_amplification=drop`), sustained traffic above
the `10000` threshold should trigger an RTBH route for `100.64.16.2` —
visible both in the `controller` web UI and as a new `192.0.2.1`-next-hop
route in `tsp-a-r1`/`tsp-a-r2`'s BGP tables. Once blocked, the route stays
in place for at least `udp_amplification.timeout` minutes (`2` here) from
when it was first triggered, and is only removed once that window has
passed **and** the attack has actually stopped — a persistent attack keeps
it blocked indefinitely regardless of the timeout value.

## Bootstrap scripts (`*.sh`)

Every FRR node's `<node>.sh` (run via `exec:` in `lab.yml`) does the same
three things: create `/etc/frr/logs` owned by `frr:frr` (0775), and
`ip route del default` so the container's Docker-assigned default route
doesn't interfere with the static/BGP-learned routing the lab establishes.
Five of the six scripts (`isp-a-r1`, `isp-b-r1`, `tsp-a-r2`, `tsp-a-r3`,
`cust-a-r1`) are identical — none carry any extra commented-out config.
`tsp-a-r1.sh` has one addition: it starts `hsflowd` at the end (see
[DDoS mitigation](#ddos-mitigation-sflow--ddos-protect)).

Three of the four customer end hosts are configured by a bound
`customers/*.sh` script; `red` inlines the same steps directly in `lab.yml`
instead (see [Topology](#topology)):
- `red` (inline in `lab.yml`), `blue.sh`, `green.sh`: bring up `eth1` with a
  static /29 address, replace the default route via the upstream FRR
  router, then create a `service0` dummy interface holding the "owned"
  customer subnet (100.64.4.1/24, 100.64.12.1/24, 100.64.20.1/24
  respectively) — this is what the corresponding static route on the
  upstream router advertises into BGP.
- `pink.sh`: same addressing/default-route pattern (100.64.21.2/29 via
  `cust-a-r1`), but has no `service0` — pink itself *is* the
  100.64.21.0/24 block cust-a-r1 originates.

## Observability stack

**Logging** (always on, part of `lab.yml`): every FRR container binds a
shared `logs` volume and writes `/etc/frr/logs/<hostname>.log`. `promtail`
tails that volume (`promtail-config.yml`) and ships to `loki`
(`loki-config.yml`). `grafana` (image `grafana/grafana:12.0.2`, port
`3000`, `admin`/`bgplab`) is provisioned with a Loki datasource and a
dashboard (`grafana/provisioning/dashboards/network.json`, titled "Network").

**BMP pipeline** (optional, separate compose stack in `bmp/`, not part of
`lab.yml`): `docker-compose.yml` in `bmp/` runs Kafka (KRaft single-node,
host port `9092`), `kafka-ui` (`:9000`), GoBMP as `bmp-collector` (listens on
`5000` on the shared `br-frr-bgp` clab network, no host port), and
ClickHouse (`:8123` HTTP / `:9001` native), initialized from
`bmp/clickhouse-init.sql`. Grafana is also provisioned with a ClickHouse
datasource (`database: bmp`, `host: clickhouse:8123`) to visualize the
ingested BMP data. See `bmp/README.md` for the Kafka→ClickHouse ingestion
pattern in detail.

**sFlow telemetry** (part of `lab.yml`): `hsflowd`
exports sampled traffic + interface counters to the `controller` node
(`sflow/ddos-protect`, web UI on `:8008`) for flow analytics and automated
RTBH/FlowSpec mitigation — see
[DDoS mitigation](#ddos-mitigation-sflow--ddos-protect) for the full
telemetry + BGP-injection design.

## Running the lab

```bash
make all
```

Nodes are named `clab-frr-bgp-<node>` (e.g. `clab-frr-bgp-tsp-a-r1`).
`clab-frr-bgp/ansible-inventory.yml` and `nornir-simple-inventory.yml` are
containerlab-generated inventories for automation against the deployed
management addresses. Grafana is reachable at `http://localhost:3000`
(`admin` / `bgplab`) once the lab is up, and the `ddos-protect` web UI at
`http://localhost:8008`. To bring up the optional BMP pipeline,
`docker compose -f bmp/docker-compose.yml up -d` after the clab topology is
deployed (it joins the same `br-frr-bgp` network by name).
