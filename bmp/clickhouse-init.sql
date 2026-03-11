-- Kafka → ClickHouse flow:
-- Kafka topics (gobmp.parsed.peer, gobmp.parsed.unicast_prefix_v4, gobmp.parsed.unicast_prefix_v6)
-- → Kafka engine tables (streaming readers)
-- → materialized views (continuous ingest)
-- → MergeTree tables (persistent storage for Grafana queries).

-- Database for BMP lab ingestion (created once, reused across restarts).
CREATE DATABASE IF NOT EXISTS bmp;

-- Persistent table for gobmp.parsed.peer messages (raw JSON payload + ingestion timestamp).
CREATE TABLE IF NOT EXISTS bmp.gobmp_parsed_peer
(
  ingested_at DateTime DEFAULT now(),
  payload String
)
ENGINE = MergeTree
ORDER BY ingested_at;

-- Kafka engine table reads gobmp.parsed.peer from Kafka (no storage, streaming only).
CREATE TABLE IF NOT EXISTS bmp.gobmp_parsed_peer_kafka
(
  payload String
)
ENGINE = Kafka('kafka:9093', 'gobmp.parsed.peer', 'clickhouse', 'JSONAsString')
SETTINGS kafka_num_consumers = 1, kafka_thread_per_consumer = 0;

-- Materialized view consumes the Kafka table and writes into the MergeTree table.
CREATE MATERIALIZED VIEW IF NOT EXISTS bmp.mv_gobmp_parsed_peer
TO bmp.gobmp_parsed_peer
AS
SELECT now() AS ingested_at, payload
FROM bmp.gobmp_parsed_peer_kafka;

-- Persistent table for gobmp.parsed.unicast_prefix_v4 messages.
CREATE TABLE IF NOT EXISTS bmp.gobmp_unicast_prefix_v4
(
  ingested_at DateTime DEFAULT now(),
  payload String
)
ENGINE = MergeTree
ORDER BY ingested_at;

-- Kafka engine table reads gobmp.parsed.unicast_prefix_v4 from Kafka.
CREATE TABLE IF NOT EXISTS bmp.gobmp_unicast_prefix_v4_kafka
(
  payload String
)
ENGINE = Kafka('kafka:9093', 'gobmp.parsed.unicast_prefix_v4', 'clickhouse', 'JSONAsString')
SETTINGS kafka_num_consumers = 1, kafka_thread_per_consumer = 0;

-- Materialized view persists v4 prefix messages into ClickHouse.
CREATE MATERIALIZED VIEW IF NOT EXISTS bmp.mv_gobmp_unicast_prefix_v4
TO bmp.gobmp_unicast_prefix_v4
AS
SELECT now() AS ingested_at, payload
FROM bmp.gobmp_unicast_prefix_v4_kafka;

-- Persistent table for gobmp.parsed.unicast_prefix_v6 messages.
CREATE TABLE IF NOT EXISTS bmp.gobmp_unicast_prefix_v6
(
  ingested_at DateTime DEFAULT now(),
  payload String
)
ENGINE = MergeTree
ORDER BY ingested_at;

-- Kafka engine table reads gobmp.parsed.unicast_prefix_v6 from Kafka.
CREATE TABLE IF NOT EXISTS bmp.gobmp_unicast_prefix_v6_kafka
(
  payload String
)
ENGINE = Kafka('kafka:9093', 'gobmp.parsed.unicast_prefix_v6', 'clickhouse', 'JSONAsString')
SETTINGS kafka_num_consumers = 1, kafka_thread_per_consumer = 0;

-- Materialized view persists v6 prefix messages into ClickHouse.
CREATE MATERIALIZED VIEW IF NOT EXISTS bmp.mv_gobmp_unicast_prefix_v6
TO bmp.gobmp_unicast_prefix_v6
AS
SELECT now() AS ingested_at, payload
FROM bmp.gobmp_unicast_prefix_v6_kafka;
