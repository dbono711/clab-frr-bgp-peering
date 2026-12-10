# BMP pipeline

```text
tsp-a-r1 / r2 / r3                gobmp              kafka                clickhouse            grafana
bgpd -M bmp  ──BMP (tcp/5000)──▶  172.16.1.32  ──▶  172.16.1.30:9093  ──▶  172.16.1.33 (db bmp)  ──▶  "BGP Peering — BMP"
```

All four services are `lab.yml` nodes with fixed mgmt IPs. `kafka-ui`, `gobmp` and `clickhouse` wait for Kafka's healthcheck before starting. Routers use `bmp connect 172.16.1.32 port 5000 ... source-interface eth0`.

| Service | Mgmt IP | Host port |
|---|---|---|
| kafka | 172.16.1.30 | `9092` (HOST listener; lab containers use `172.16.1.30:9093`) |
| kafka-ui | 172.16.1.31 | `9000` |
| gobmp | 172.16.1.32 | none (routers reach it over `br-frr-bgp`) |
| clickhouse | 172.16.1.33 | `8123` HTTP, `9001` native |

## What each router sends

| Router | `bmp monitor` | Lands in |
|---|---|---|
| tsp-a-r1, tsp-a-r2, tsp-a-r3 | `ipv4 unicast` pre-policy + post-policy + loc-rib | `gobmp_parsed_unicast` (stage `pre` / `post` / `loc-rib`) |
| isp-a-r1, isp-b-r1, cust-a-r1 | none (other ASes) | |

Pre-policy relies on `soft-reconfiguration inbound` on every TSP-A neighbor (Adj-RIB-In retained). FRR's BMP can't monitor `ipv4 flowspec`, so sFlow-RT's FlowSpec rules (`filter` action) are invisible here. Its RTBH routes (`drop` action) are visible.

## Files

- `clickhouse-init.sql`: schema, run by the ClickHouse entrypoint on first start. ClickHouse has no volume, so every `make lab` starts empty and re-ingests from Kafka.
- `clickhouse-config.d/kafka.xml`: librdkafka settings. `auto_offset_reset=earliest` matters most (see gotchas).
- `clickhouse-users.d/00-default-user.xml`: passwordless `default` user reachable from the lab network.

## Tables and views (database `bmp`)

| Object | Purpose |
|---|---|
| `gobmp_parsed_peer` → `peer_state` | Latest Up/Down per (speaker, neighbor), with the ASN, last down reason and down-event count. Loc-RIB pseudo-peers are excluded and listed separately in `locrib_instances`. |
| `gobmp_parsed_unicast` → `unicast_rib` | Current IPv4 routes per speaker, stage (`pre`/`post`/`loc-rib`) and source peer. Typed columns: AS path, origin AS, local-pref, MED, communities, originator. |
| `policy_filtered` | Per (speaker, peer): pre-policy count, post-policy count, and the prefixes the inbound route-map rejected. |
| `policy_check` | `prefix_expect` vs Loc-RIB: present, `community_ok`, `local_pref_ok`. |
| `bogon_leaks` | Post-policy/Loc-RIB routes that should have been filtered (RFC 5735, default, longer than /24 outside 100.64.16.0/21). Should always be empty. |
| `rtbh_active` | Black-holed prefixes (/32 → 192.0.2.1 or community 64514:666), classified as `sflow-rt` or `customer-signaled`. |
| `router_names` / `bmp_name()` | Maps mgmt IP, loopback or link address to hostname. |
| `community_name()`, `bmp_reason_name()`, `is_bogon()` | Community alias names (from `bgp community alias`), BMP Peer Down reasons, and the RFC5735 prefix-list as a function. |
| `session_expect`, `prefix_expect` | The as-built design. **Keep them in sync** with `frr.conf` when sessions or policies change. |

Every route table keeps the raw gobmp JSON in `payload`, so fields that aren't extracted can still be read with `JSONExtract*`.

## Gotchas

- **The speaker identity is `router_ip`**, which is the mgmt IP or a BGP local address, depending on the Peer Up message. Always resolve it with `bmp_name(router_ip)`. Peer-down messages carry no `local_bgp_id`, so never key on that.
- **Numeric JSON fields need `JSONExtractUInt`.** `JSONExtractString` returns `''` for a JSON number, so `toUInt32OrZero(JSONExtractString(...))` silently yields 0.
- **Pre vs post comes from `is_adj_rib_in_post_policy`.** gobmp doesn't set `is_prepolicy` on route rows.
- **Loc-RIB rows have `peer_ip = 0.0.0.0`.** BMP Loc-RIB doesn't say which peer the best path came from, so use `nexthop` and `as_path`.
- **Withdrawals carry no attributes.** A `del` row has no next-hop or communities, so match withdrawals by prefix (see the RTBH timeseries).
- **`PE-CLIENTS-OUT` rewrites the owned /22s to next-hop 192.0.2.1 toward tsp-a-r3.** That isn't RTBH, which is why `rtbh_active` only counts 192.0.2.1 for /32s.
- **Messages published before ClickHouse joins are lost unless `auto_offset_reset=earliest` is set.** Routers dump their RIB within seconds of boot, before ClickHouse is up. Hence `clickhouse-config.d/kafka.xml`.
- **A throwing materialized view stalls its Kafka table.** The MV fails on every retry of the same batch, so nothing more is ingested. ClickHouse evaluates both branches of `if()`, so every extraction must be non-throwing. To diagnose:
  `SELECT table, num_messages_read, exceptions.text FROM system.kafka_consumers`.
- **Each Kafka table has its own consumer group** (`clickhouse.<topic>`).
- **gobmp is pinned by digest** in `lab.yml`. Older `latest` builds stamped `router_ip = 0.0.0.0` and the same `router_hash` on every speaker.
