# BMP → Kafka → ClickHouse → Grafana (Lab)

## Overview
Captures BMP messages from FRR routers, publishes them to Kafka with GoBMP, ingests them into ClickHouse, and visualizes them in Grafana.

## Flow (end-to-end)
1. **FRR routers → GoBMP (BMP TCP)**: `tsp-a-r1`, `tsp-a-r2`, and `tsp-a-r3` each have a `bmp targets GOBMP` block monitoring plain IPv4 unicast — `bmp monitor ipv4 unicast post-policy` **and** `bmp monitor ipv4 unicast loc-rib` — streaming BMP messages to the collector on `5000`. This lab has no EVPN/VXLAN anywhere, so there's no `bmp monitor ipv4 evpn` target on any router. Peer up/down state is always emitted regardless of what's monitored. The ISP routers and `cust-a-r1` have no BMP config at all.
2. **GoBMP → Kafka (JSON)**: GoBMP parses BMP/BGP attributes into structured JSON and publishes to a fixed set of topics. The ones this lab actually populates are:
   - `gobmp.parsed.peer` (peer up/down events and metadata)
   - `gobmp.parsed.unicast_prefix_v4` (IPv4 unicast routes; both post-policy and loc-rib entries land in the same topic, distinguished by the `is_loc_rib` flag in the payload)

   **What is actually monitored:** peer state plus IPv4 unicast, on all three TSP-A routers. The ClickHouse schema also defines a `gobmp.parsed.evpn` table (same ingestion pattern as `unicast_prefix_v4`), but since no router here ever monitors EVPN, that table and topic never receive data — it's inert schema, not a live part of this lab's pipeline. There is no `unicast_prefix_v6` table: this lab doesn't use IPv6 anywhere, so no v6 topic is ever produced.

   **Where these topic names come from:** they are not configured here — they are defined by GoBMP itself. The collector has a hard-coded set of topic-name constants (all prefixed `gobmp.parsed.`), one per message category (peer, evpn, unicast prefixes, LS node/link/prefix, SR policy, etc.). GoBMP creates each topic the first time it has a message of that type to publish, so the topics that actually appear depend on what the routers send.

   **Note on `--split-af`:** the collector's **`--split-af=true`** flag (see `docker-compose.yml`) splits *unicast/L3VPN* prefixes by address family into `_v4` / `_v6` topics (e.g. `gobmp.parsed.unicast_prefix_v4` vs. a combined `gobmp.parsed.unicast_prefix` without the flag). Since this lab is IPv4-only, only the `_v4` topic is ever populated.

   **How to confirm the live topic list:** open the Kafka UI at `http://localhost:9000` — it lists every topic GoBMP has actually created, which is the authoritative, empirical source (the constants above are the definitive *possible* set; the UI shows the *present* set). This is how the topic names wired into the SQL were determined.

3. **Kafka → ClickHouse (ingest pipeline)**: Kafka Engine tables act as streaming readers for each topic (`JSONAsString`). Materialized views insert rows into MergeTree tables. `kafka_partition` and `kafka_offset` are captured from Kafka virtual columns alongside an `ingested_at DateTime64(3)` timestamp, giving a tie-free ordering key for "latest event per peer" queries.
4. **Grafana → ClickHouse (visualization)**: dashboards query the MergeTree tables (and the `bmp.peer_state` VIEW for current peer state) in the `bmp` database.

## State diagram
```mermaid
stateDiagram-v2
    [*] --> FRR
    FRR --> GoBMP: BMP TCP (port 5000)
    GoBMP --> Kafka: JSON messages
    Kafka --> CHKafka: Kafka Engine tables
    CHKafka --> CHMV: Materialized views
    CHMV --> CHMergeTree: MergeTree tables
    CHMergeTree --> Grafana: SQL queries
    Grafana --> [*]

    state CHKafka as "ClickHouse Kafka Engine"
    state CHMV as "ClickHouse MVs"
    state CHMergeTree as "ClickHouse MergeTree"
```

## Services (docker-compose.yml)
- **kafka**: broker (`9092` host, `9093` internal); health-gated via `bash /dev/tcp` probe (image is GraalVM native — no JVM, so `kafka-*.sh` tools cannot be used)
- **kafka-ui**: web UI for topics (`http://localhost:9000`)
- **bmp-collector**: GoBMP (`--source-port=5000`, `--kafka-server=kafka:9093`). Note there is intentionally **no host port mapping** for `5000` — the FRR routers reach the collector over the shared clab bridge (`br-frr-bgp`) by its container name/IP (`bmp-collector:5000`), so it never needs to be exposed on the host. On the FRR side, each router points its `bmp targets` monitoring session at that address.
- **clickhouse**: HTTP `8123`, native `9001`

## ClickHouse ingestion pattern
```
Kafka Engine table → Materialized View → MergeTree table
```
For `gobmp.parsed.peer`, the MV extracts BGP fields into **typed columns** at ingest time (no per-query JSON parsing). A `bmp.peer_state` VIEW on top provides current state (one row per router/neighbor pair) keyed on `kafka_offset` for tie-free "latest event" resolution.

For `gobmp.parsed.unicast_prefix_v4` (this lab's active route table), the full JSON payload is stored alongside the Kafka offset rather than typed columns — Grafana panels extract fields with `JSONExtractString`/`JSONExtractUInt` per query. `gobmp.parsed.evpn` uses the same raw-JSON pattern but stays empty in this lab (no EVPN monitoring configured on any router).

## Grafana
Install the ClickHouse datasource plugin and point it at:
- Host: `clickhouse`
- Port: `8123`
- Database: `bmp`

Key tables / views this lab's dashboard (`grafana/provisioning/dashboards/network.json`, "Network") actually queries:

| Object | Type | Purpose |
| ------ | ---- | ------- |
| `bmp.gobmp_parsed_peer` | MergeTree | Raw peer event log (typed columns) |
| `bmp.peer_state` | VIEW | Current state per peer — Peers Up/Down and Peer State panels |
| `bmp.gobmp_parsed_unicast_prefix_v4` | MergeTree | IPv4 unicast prefix log (raw JSON + offset) — Active IPv4 Prefixes (Post-Policy/Loc-RIB), Active IPv4 Unicast Routes, and IPv4 Route Event Log panels |

`bmp.gobmp_parsed_evpn` also exists (created by `bmp/clickhouse-init.sql`, same shape as `unicast_prefix_v4`) but isn't queried by anything in this lab — no dashboard panel references it, since no router ever populates it.
