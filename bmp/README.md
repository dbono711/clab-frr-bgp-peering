# BMP → Kafka → ClickHouse → Grafana (Lab)

## Overview
Captures BMP messages from FRR routers, publishes them to Kafka with GoBMP, ingests them into ClickHouse, and visualizes them in Grafana.

## Flow (end-to-end)
1. **FRR routers → GoBMP (BMP TCP)**: routers stream BMP messages to the collector on `5000`.
2. **GoBMP → Kafka (JSON)**: GoBMP parses BMP into JSON records and publishes them to topics. For example:
   - `gobmp.parsed.peer` (peer up/down events and metadata)
   - `gobmp.parsed.unicast_prefix_v4` (IPv4 prefixes)
   - `gobmp.parsed.unicast_prefix_v6` (IPv6 prefixes)
3. **Kafka → ClickHouse (ingest pipeline)**: Kafka Engine tables read the JSON payloads; materialized views insert them into MergeTree tables for durable storage and fast queries.
4. **Grafana → ClickHouse (visualization)**: dashboards query the MergeTree tables in the `bmp` database.

## Services (docker-compose.yml)
- **kafka**: broker (`9092` host, `9093` internal)
- **kafka-ui**: web UI for topics (`http://localhost:9000`)
- **bmp-collector**: GoBMP (`--source-port=5000`, `--kafka-server=kafka:9093`)
- **clickhouse**: HTTP `8123`, native `9001`

## ClickHouse ingestion pattern
Kafka Engine table → Materialized View → MergeTree table  
This keeps ingestion automatic and tables queryable for Grafana.

## Grafana
Install the ClickHouse datasource plugin and point it at:
- Host: `clickhouse`
- Port: `8123`
- Database: `bmp`
