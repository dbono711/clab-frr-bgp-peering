-- BMP → ClickHouse schema for the FRR BGP peering lab.
--
-- Flow:  FRR bgpd (-M bmp) → gobmp (172.16.1.32:5000) → Kafka (172.16.1.30:9093)
--        → Kafka engine tables → materialized views → MergeTree tables → Grafana
--
-- BMP speakers: tsp-a-r1, tsp-a-r2, tsp-a-r3 (AS 64514), each with
--   bmp monitor ipv4 unicast pre-policy    Adj-RIB-In before the inbound route-map
--   bmp monitor ipv4 unicast post-policy   Adj-RIB-In after it
--   bmp monitor ipv4 unicast loc-rib       best paths
-- The ISP routers and cust-a-r1 are "other ASes" and deliberately send no BMP.
-- FRR's BMP can't monitor ipv4 flowspec, so sFlow-RT FlowSpec rules are not
-- visible here; RTBH (sFlow-RT `drop` / customer 64514:666) is.
--
-- Topics (gobmp --split-af=true):
--   gobmp.parsed.peer                peer up/down (+ loc-rib pseudo-peer)
--   gobmp.parsed.unicast_prefix_v4   IPv4 unicast routes, all three stages
--
-- Each Kafka engine table has its OWN consumer group ('clickhouse.<topic>').
-- If a table stops filling, check its consumer:
--   SELECT table, num_messages_read, exceptions.text FROM system.kafka_consumers
--
-- Every table keeps kafka_partition/kafka_offset (offset is the tie-free "latest
-- event" key for argMax) and the raw JSON `payload`, so anything not extracted
-- into a typed column is still queryable with JSONExtract*.
--
-- Router identity: gobmp stamps every row with `router_ip` (the speaker's BMP
-- identity: its mgmt IP 172.16.1.y or a BGP local address, depending on which
-- Peer Up gobmp latched first). All forms are in bmp.router_names, so views
-- always resolve the speaker with bmp_name(router_ip). Peer-down messages carry
-- no local_bgp_id, so never key on that.
--
-- MV rule: an expression that THROWS in a materialized view stalls its Kafka
-- table forever (same batch retried). ClickHouse evaluates both branches of
-- if(), so every extraction below is non-throwing (…OrZero / JSONExtract*).

CREATE DATABASE IF NOT EXISTS bmp;

-- =============================================================================
-- REFERENCE DATA + HELPER FUNCTIONS
-- Keep these in sync with frr.conf / lab.yml when the topology or policy changes.
-- =============================================================================

-- Every identifier a router shows up as in BMP data → hostname.
-- (ClickHouse does not allow comments inside a VALUES list.)
CREATE TABLE IF NOT EXISTS bmp.router_names
(
  key       String,
  hostname  String,
  role      LowCardinality(String)
)
ENGINE = MergeTree
ORDER BY key;

TRUNCATE TABLE bmp.router_names;
INSERT INTO bmp.router_names (key, hostname, role) VALUES
  ('192.168.3.1', 'tsp-a-r1', 'tsp'), ('172.16.1.4', 'tsp-a-r1', 'tsp'), ('10.10.1.6', 'tsp-a-r1', 'tsp'),
  ('10.10.1.13', 'tsp-a-r1', 'tsp'),  ('10.10.1.17', 'tsp-a-r1', 'tsp'),
  ('192.168.3.2', 'tsp-a-r2', 'tsp'), ('172.16.1.5', 'tsp-a-r2', 'tsp'), ('10.10.1.10', 'tsp-a-r2', 'tsp'),
  ('10.10.1.14', 'tsp-a-r2', 'tsp'),  ('10.10.1.21', 'tsp-a-r2', 'tsp'),
  ('192.168.3.3', 'tsp-a-r3', 'tsp'), ('172.16.1.6', 'tsp-a-r3', 'tsp'), ('10.10.1.18', 'tsp-a-r3', 'tsp'),
  ('10.10.1.22', 'tsp-a-r3', 'tsp'),  ('100.64.16.9', 'tsp-a-r3', 'tsp'), ('100.64.16.17', 'tsp-a-r3', 'tsp'),
  ('192.168.1.1', 'isp-a-r1', 'isp'), ('10.10.1.5', 'isp-a-r1', 'isp'), ('172.16.1.2', 'isp-a-r1', 'isp'),
  ('192.168.2.1', 'isp-b-r1', 'isp'), ('10.10.1.9', 'isp-b-r1', 'isp'), ('172.16.1.3', 'isp-b-r1', 'isp'),
  ('192.168.4.1', 'cust-a-r1', 'customer'), ('100.64.16.10', 'cust-a-r1', 'customer'),
  ('100.64.16.18', 'cust-a-r1', 'customer'), ('172.16.1.7', 'cust-a-r1', 'customer'),
  ('172.16.1.23', 'sflow-rt', 'controller'),
  ('192.0.2.1', 'BLACKHOLE', 'discard');

CREATE DICTIONARY IF NOT EXISTS bmp.router_dict
(
  key       String,
  hostname  String,
  role      String
)
PRIMARY KEY key
SOURCE(CLICKHOUSE(DB 'bmp' TABLE 'router_names'))
LIFETIME(MIN 0 MAX 300)
LAYOUT(COMPLEX_KEY_HASHED());

-- bmp_name('172.16.1.4') = 'tsp-a-r1'; unknown addresses pass through unchanged.
CREATE FUNCTION IF NOT EXISTS bmp_name AS (x) ->
  dictGetOrDefault('bmp.router_dict', 'hostname', tuple(x), x);

-- `bgp community alias` names from the TSP-A frr.conf files, plus well-knowns.
CREATE FUNCTION IF NOT EXISTS community_name AS (c) ->
  transform(c,
    ['64514:10', '64514:11', '64514:100', '64514:666', '64514:999',
     '65535:65281', '65535:65282', '65535:666'],
    ['CUSTOMER-REDIST-STATIC-PREFIXES', 'CUSTOMER-LEARNED-PREFIXES', 'OWNED-PREFIXES',
     'BLACKHOLE', 'INTERNET-LEARNED-PREFIXES',
     'no-export', 'no-advertise', 'BLACKHOLE (RFC 7999)'],
    c);

-- BMP Peer Down reason codes (RFC 7854 §4.9, RFC 9069).
CREATE FUNCTION IF NOT EXISTS bmp_reason_name AS (r) ->
  transform(toUInt8(r), [0, 1, 2, 3, 4, 5, 6],
    ['', 'local close (NOTIFICATION)', 'local close (no NOTIFICATION)',
     'remote close (NOTIFICATION)', 'remote close (no NOTIFICATION)',
     'peer de-configured', 'local close (TLV)'],
    toString(r));

-- RFC 5735 special-use space: must never appear post-policy or in a Loc-RIB.
-- Mirrors the RFC5735 prefix-list on the TSP routers.
CREATE FUNCTION IF NOT EXISTS is_bogon AS (p) ->
  arrayExists(r -> isIPAddressInRange(p, r),
    ['0.0.0.0/8', '10.0.0.0/8', '127.0.0.0/8', '169.254.0.0/16', '172.16.0.0/12',
     '192.0.0.0/24', '192.0.2.0/24', '192.168.0.0/16', '198.18.0.0/15',
     '198.51.100.0/24', '203.0.113.0/24', '224.0.0.0/4', '240.0.0.0/4']);

-- Every BGP session a BMP speaker should report.
CREATE TABLE IF NOT EXISTS bmp.session_expect
(
  router        String,
  neighbor      String,                   -- as seen in peer remote_ip
  neighbor_name String,
  remote_asn    UInt32,
  kind          LowCardinality(String),   -- ebgp-transit | ebgp-customer | ibgp | controller
  afs           String
)
ENGINE = MergeTree
ORDER BY (router, neighbor);

TRUNCATE TABLE bmp.session_expect;
INSERT INTO bmp.session_expect VALUES
  ('tsp-a-r1', '10.10.1.5',    'isp-a-r1',  64512, 'ebgp-transit',  'ipv4-unicast'),
  ('tsp-a-r1', '192.168.3.2',  'tsp-a-r2',  64514, 'ibgp',          'ipv4-unicast ipv4-flowspec'),
  ('tsp-a-r1', '192.168.3.3',  'tsp-a-r3',  64514, 'ibgp',          'ipv4-unicast'),
  ('tsp-a-r1', '172.16.1.23',  'sflow-rt',  64514, 'controller',    'ipv4-unicast ipv4-flowspec'),
  ('tsp-a-r2', '10.10.1.9',    'isp-b-r1',  64513, 'ebgp-transit',  'ipv4-unicast'),
  ('tsp-a-r2', '192.168.3.1',  'tsp-a-r1',  64514, 'ibgp',          'ipv4-unicast ipv4-flowspec'),
  ('tsp-a-r2', '192.168.3.3',  'tsp-a-r3',  64514, 'ibgp',          'ipv4-unicast'),
  ('tsp-a-r2', '172.16.1.23',  'sflow-rt',  64514, 'controller',    'ipv4-unicast ipv4-flowspec'),
  ('tsp-a-r3', '192.168.3.1',  'tsp-a-r1',  64514, 'ibgp',          'ipv4-unicast'),
  ('tsp-a-r3', '192.168.3.2',  'tsp-a-r2',  64514, 'ibgp',          'ipv4-unicast'),
  ('tsp-a-r3', '100.64.16.10', 'cust-a-r1', 64515, 'ebgp-customer', 'ipv4-unicast'),
  ('tsp-a-r3', '100.64.16.18', 'cust-a-r1', 64515, 'ebgp-customer', 'ipv4-unicast');

-- Routing-policy intent: every TSP-A Loc-RIB must hold these prefixes, tagged
-- with this community (and this local-pref, where the policy sets one; 0 = any).
CREATE TABLE IF NOT EXISTS bmp.prefix_expect
(
  speaker     String,
  prefix      String,
  community   String,
  local_pref  UInt32,
  intent      String
)
ENGINE = MergeTree
ORDER BY (speaker, prefix);

TRUNCATE TABLE bmp.prefix_expect;
INSERT INTO bmp.prefix_expect
SELECT s, p.1, p.2, p.3, p.4
FROM (SELECT arrayJoin(['tsp-a-r1', 'tsp-a-r2', 'tsp-a-r3']) AS s) AS speakers
CROSS JOIN
(
  SELECT arrayJoin([
    ('100.64.16.0/22', '64514:100', 0,  'owned aggregate (BGP-REDIST-STATIC)'),
    ('100.64.20.0/22', '64514:100', 0,  'owned aggregate (BGP-REDIST-STATIC)'),
    ('100.64.20.0/24', '64514:10',  0,  'customer static (tsp-a-r3 CUSTOMER-STATIC)'),
    ('100.64.21.0/24', '64514:11',  0,  'customer-learned (cust-a-r1 via CUSTOMER-IN)'),
    ('100.64.0.0/22',  '64514:999', 90, 'ISP-A prefix (ISP-*-IN)'),
    ('100.64.4.0/22',  '64514:999', 90, 'ISP-A prefix (ISP-*-IN)'),
    ('100.64.8.0/22',  '64514:999', 90, 'ISP-B prefix (ISP-*-IN)'),
    ('100.64.12.0/22', '64514:999', 90, 'ISP-B prefix (ISP-*-IN)')
  ]) AS p
) AS intents;

-- =============================================================================
-- PEER (gobmp.parsed.peer)
-- =============================================================================

CREATE TABLE IF NOT EXISTS bmp.gobmp_parsed_peer
(
  kafka_partition  UInt64,
  kafka_offset     UInt64,
  ingested_at      DateTime64(3) DEFAULT now64(3),
  action           LowCardinality(String),  -- 'add' (up) / 'down'
  router_ip        String,                  -- BMP speaker; resolve with bmp_name()
  local_bgp_id     String,                  -- set on 'add' only
  local_ip         String,
  local_asn        UInt32,
  remote_ip        String,                  -- neighbor; ''/'0.0.0.0' = loc-rib pseudo-peer
  remote_bgp_id    String,
  remote_asn       UInt32,
  peer_rd          String,
  peer_type        UInt8,                   -- 0 global, 3 loc-rib
  bmp_reason       UInt8,                   -- down events only; see bmp_reason_name()
  is_loc_rib       Bool,
  bmp_timestamp    DateTime64(3),
  payload          String
)
ENGINE = MergeTree
ORDER BY (router_ip, remote_ip, peer_rd, kafka_offset);

CREATE TABLE IF NOT EXISTS bmp.gobmp_parsed_peer_kafka (payload String)
ENGINE = Kafka('172.16.1.30:9093', 'gobmp.parsed.peer', 'clickhouse.gobmp.parsed.peer', 'JSONAsString')
SETTINGS kafka_num_consumers = 1, kafka_thread_per_consumer = 0;

-- Numeric JSON fields use JSONExtractUInt: JSONExtractString returns '' for a
-- JSON number, which would silently turn every ASN into 0.
CREATE MATERIALIZED VIEW IF NOT EXISTS bmp.mv_gobmp_parsed_peer
TO bmp.gobmp_parsed_peer
AS
SELECT
  _partition                                                                  AS kafka_partition,
  _offset                                                                     AS kafka_offset,
  now64(3)                                                                    AS ingested_at,
  JSONExtractString(payload, 'action')                                        AS action,
  JSONExtractString(payload, 'router_ip')                                     AS router_ip,
  JSONExtractString(payload, 'local_bgp_id')                                  AS local_bgp_id,
  JSONExtractString(payload, 'local_ip')                                      AS local_ip,
  toUInt32(JSONExtractUInt(payload, 'local_asn'))                             AS local_asn,
  JSONExtractString(payload, 'remote_ip')                                     AS remote_ip,
  JSONExtractString(payload, 'remote_bgp_id')                                 AS remote_bgp_id,
  toUInt32(JSONExtractUInt(payload, 'remote_asn'))                            AS remote_asn,
  JSONExtractString(payload, 'peer_rd')                                       AS peer_rd,
  toUInt8(JSONExtractUInt(payload, 'peer_type'))                              AS peer_type,
  toUInt8(JSONExtractUInt(payload, 'bmp_reason'))                             AS bmp_reason,
  JSONExtractBool(payload, 'is_loc_rib')                                      AS is_loc_rib,
  parseDateTime64BestEffortOrZero(JSONExtractString(payload, 'timestamp'), 3) AS bmp_timestamp,
  payload                                                                     AS payload
FROM bmp.gobmp_parsed_peer_kafka;

-- Current state of every real BGP session, one row per (speaker, neighbor).
CREATE VIEW IF NOT EXISTS bmp.peer_state AS
SELECT
  bmp_name(router_ip)                                     AS router,
  remote_ip                                               AS neighbor,
  bmp_name(remote_ip)                                     AS neighbor_name,
  argMaxIf(remote_asn, kafka_offset, remote_asn > 0)      AS remote_asn,
  argMaxIf(remote_bgp_id, kafka_offset, remote_bgp_id != '') AS remote_bgp_id,
  if(argMax(action, kafka_offset) = 'add', 'Up', 'Down')  AS state,
  bmp_reason_name(argMaxIf(bmp_reason, kafka_offset, action = 'down')) AS last_down_reason,
  countIf(action = 'down')                                AS down_events,
  max(ingested_at)                                        AS last_change
FROM bmp.gobmp_parsed_peer
WHERE is_loc_rib = false AND remote_ip NOT IN ('', '0.0.0.0', '::')
GROUP BY router, neighbor;

-- Loc-RIB instances each speaker exports.
CREATE VIEW IF NOT EXISTS bmp.locrib_instances AS
SELECT
  bmp_name(router_ip)                                     AS router,
  peer_rd,
  if(argMax(action, kafka_offset) = 'add', 'Up', 'Down')  AS state,
  max(ingested_at)                                        AS last_change
FROM bmp.gobmp_parsed_peer
WHERE is_loc_rib = true
GROUP BY router, peer_rd;

-- =============================================================================
-- UNICAST (gobmp.parsed.unicast_prefix_v4)
-- One table for all three stages: pre-policy, post-policy, loc-rib.
-- =============================================================================

CREATE TABLE IF NOT EXISTS bmp.gobmp_parsed_unicast
(
  kafka_partition  UInt64,
  kafka_offset     UInt64,
  ingested_at      DateTime64(3) DEFAULT now64(3),
  action           LowCardinality(String),  -- 'add' | 'del'
  router_ip        String,                  -- BMP speaker; resolve with bmp_name()
  peer_ip          String,                  -- neighbor the route came from; '0.0.0.0' on loc-rib
  peer_asn         UInt32,
  prefix           String,
  prefix_len       UInt8,
  nexthop          String,
  as_path          Array(UInt32),
  as_path_count    UInt16,
  origin_as        UInt32,
  origin           LowCardinality(String),  -- igp | egp | incomplete
  local_pref       UInt32,
  med              UInt32,
  communities      Array(String),           -- e.g. ['64514:100', '64514:999']
  originator_id    String,
  cluster_list     String,
  is_adj_rib_in_post_policy Bool,           -- true = post-policy; false (and not loc-rib) = pre-policy
  is_loc_rib       Bool,
  is_eor           Bool,
  bmp_timestamp    DateTime64(3),
  payload          String
)
ENGINE = MergeTree
ORDER BY (router_ip, prefix, prefix_len, peer_ip, kafka_offset);

CREATE TABLE IF NOT EXISTS bmp.gobmp_parsed_unicast_prefix_v4_kafka (payload String)
ENGINE = Kafka('172.16.1.30:9093', 'gobmp.parsed.unicast_prefix_v4', 'clickhouse.gobmp.parsed.unicast_prefix_v4', 'JSONAsString')
SETTINGS kafka_num_consumers = 1, kafka_thread_per_consumer = 0;

-- as_path / community_list are arrays in current gobmp; older builds rendered
-- them as strings. Both forms are handled without throwing.
CREATE MATERIALIZED VIEW IF NOT EXISTS bmp.mv_gobmp_parsed_unicast_v4
TO bmp.gobmp_parsed_unicast
AS
SELECT
  _partition                                                                  AS kafka_partition,
  _offset                                                                     AS kafka_offset,
  now64(3)                                                                    AS ingested_at,
  JSONExtractString(payload, 'action')                                        AS action,
  JSONExtractString(payload, 'router_ip')                                     AS router_ip,
  JSONExtractString(payload, 'peer_ip')                                       AS peer_ip,
  toUInt32(JSONExtractUInt(payload, 'peer_asn'))                              AS peer_asn,
  JSONExtractString(payload, 'prefix')                                        AS prefix,
  toUInt8(JSONExtractUInt(payload, 'prefix_len'))                             AS prefix_len,
  JSONExtractString(payload, 'nexthop')                                       AS nexthop,
  if(JSONType(payload, 'base_attrs', 'as_path') = 'Array',
     JSONExtract(payload, 'base_attrs', 'as_path', 'Array(UInt32)'),
     arrayMap(x -> toUInt32OrZero(x),
       arrayFilter(x -> x != '', splitByRegexp('[^0-9]+', JSONExtractString(payload, 'base_attrs', 'as_path')))))
                                                                              AS as_path,
  toUInt16(length(as_path))                                                   AS as_path_count,
  -- gobmp sets origin_as, else fall back to the last AS in the path (0 = local).
  if(JSONExtractUInt(payload, 'origin_as') > 0,
     toUInt32(JSONExtractUInt(payload, 'origin_as')), as_path[-1])             AS origin_as,
  JSONExtractString(payload, 'base_attrs', 'origin')                          AS origin,
  toUInt32(JSONExtractUInt(payload, 'base_attrs', 'local_pref'))              AS local_pref,
  toUInt32(JSONExtractUInt(payload, 'base_attrs', 'med'))                     AS med,
  if(JSONType(payload, 'base_attrs', 'community_list') = 'Array',
     JSONExtract(payload, 'base_attrs', 'community_list', 'Array(String)'),
     arrayFilter(x -> x != '', splitByRegexp('[,\\s]+', JSONExtractString(payload, 'base_attrs', 'community_list'))))
                                                                              AS communities,
  JSONExtractString(payload, 'base_attrs', 'originator_id')                   AS originator_id,
  if(JSONType(payload, 'base_attrs', 'cluster_list') = 'String',
     JSONExtractString(payload, 'base_attrs', 'cluster_list'),
     JSONExtractRaw(payload, 'base_attrs', 'cluster_list'))                   AS cluster_list,
  JSONExtractBool(payload, 'is_adj_rib_in_post_policy')                       AS is_adj_rib_in_post_policy,
  JSONExtractBool(payload, 'is_loc_rib')                                      AS is_loc_rib,
  JSONExtractBool(payload, 'is_eor')                                          AS is_eor,
  parseDateTime64BestEffortOrZero(JSONExtractString(payload, 'timestamp'), 3) AS bmp_timestamp,
  payload                                                                     AS payload
FROM bmp.gobmp_parsed_unicast_prefix_v4_kafka;

-- Current RIB: one row per (speaker, stage, prefix, source peer) whose latest
-- event is 'add'. stage: 'pre' / 'post' (Adj-RIB-In) or 'loc-rib' (best path;
-- from_peer is '0.0.0.0' there, so use nexthop / as_path to see where it's from).
CREATE VIEW IF NOT EXISTS bmp.unicast_rib AS
SELECT
  bmp_name(router_ip)                                            AS speaker,
  multiIf(is_loc_rib, 'loc-rib', is_adj_rib_in_post_policy, 'post', 'pre')  AS stage,
  concat(prefix, '/', toString(prefix_len))                      AS prefix,
  prefix_len,
  peer_ip                                                        AS peer_address,
  bmp_name(peer_ip)                                              AS from_peer,
  argMax(peer_asn,      kafka_offset)                            AS peer_asn,
  argMax(nexthop,       kafka_offset)                            AS nexthop,
  argMax(as_path,       kafka_offset)                            AS as_path,
  argMax(origin_as,     kafka_offset)                            AS origin_as,
  argMax(origin,        kafka_offset)                            AS origin,
  argMax(local_pref,    kafka_offset)                            AS local_pref,
  argMax(med,           kafka_offset)                            AS med,
  argMax(communities,   kafka_offset)                            AS communities,
  argMax(originator_id, kafka_offset)                            AS originator_id,
  max(ingested_at)                                               AS last_seen
FROM bmp.gobmp_parsed_unicast
WHERE is_eor = false AND prefix != ''
GROUP BY speaker, stage, prefix, prefix_len, peer_address, from_peer
HAVING argMax(action, kafka_offset) = 'add';

-- What each inbound route-map rejected: Adj-RIB-In pre vs post per (speaker, peer).
CREATE VIEW IF NOT EXISTS bmp.policy_filtered AS
SELECT
  speaker,
  from_peer,
  peer_address,
  max(peer_asn)                                                  AS peer_asn,
  countIf(in_pre)                                                AS pre_policy,
  countIf(in_post)                                               AS post_policy,
  countIf(in_pre AND NOT in_post)                                AS filtered,
  arraySort(groupArrayIf(prefix, in_pre AND NOT in_post))        AS rejected
FROM
(
  SELECT speaker, from_peer, peer_address, prefix,
         max(peer_asn)        AS peer_asn,
         max(stage = 'pre')   AS in_pre,
         max(stage = 'post')  AS in_post
  FROM bmp.unicast_rib
  WHERE stage IN ('pre', 'post')
  GROUP BY speaker, from_peer, peer_address, prefix
)
GROUP BY speaker, from_peer, peer_address;

-- Policy intent vs Loc-RIB: one row per prefix_expect row.
CREATE VIEW IF NOT EXISTS bmp.policy_check AS
SELECT
  e.speaker                                                      AS speaker,
  e.prefix                                                       AS prefix,
  e.intent                                                       AS intent,
  e.community                                                    AS expected_community,
  e.local_pref                                                   AS expected_local_pref,
  r.prefix != ''                                                 AS present,
  has(r.communities, e.community)                                AS community_ok,
  r.prefix != '' AND (e.local_pref = 0 OR r.local_pref = e.local_pref) AS local_pref_ok,
  r.local_pref                                                   AS local_pref,
  r.nexthop                                                      AS nexthop,
  r.as_path                                                      AS as_path,
  r.communities                                                  AS communities
FROM bmp.prefix_expect AS e
LEFT JOIN
(
  SELECT * FROM bmp.unicast_rib WHERE stage = 'loc-rib'
) AS r ON r.speaker = e.speaker AND r.prefix = e.prefix;

-- RTBH in effect: host routes pointed at the 192.0.2.1 discard next-hop
-- (sFlow-RT `drop` action) or anything tagged BLACKHOLE (customer-signaled).
-- The owned /22 aggregates that PE-CLIENTS-OUT rewrites to 192.0.2.1 toward
-- tsp-a-r3 are not RTBH, hence the /32 test.
CREATE VIEW IF NOT EXISTS bmp.rtbh_active AS
SELECT
  prefix,
  if(hasAny(groupArrayArray(r.communities), ['64514:666', '65535:666']),
     'customer-signaled', 'sflow-rt')                            AS source,
  arraySort(groupUniqArray(r.speaker))                           AS speakers,
  any(r.nexthop)                                                 AS discard_nexthop,
  groupUniqArrayArray(r.communities)                             AS all_communities,
  min(r.last_seen)                                               AS since
FROM
(
  SELECT speaker, prefix, nexthop, communities, last_seen
  FROM bmp.unicast_rib
  WHERE stage = 'loc-rib'
    AND (hasAny(communities, ['64514:666', '65535:666'])
         OR (nexthop = '192.0.2.1' AND prefix_len = 32))
) AS r
GROUP BY prefix;

-- Route leaks / bogons that got PAST policy: RFC 5735 space, the default route,
-- or anything longer than /24 outside TSP-A's own 100.64.16.0/21. RTBH routes
-- are intentionally /32 and are excluded.
CREATE VIEW IF NOT EXISTS bmp.bogon_leaks AS
SELECT
  speaker, stage, prefix, from_peer, nexthop, as_path, communities, last_seen,
  multiIf(prefix_len = 0, 'default route',
          is_bogon(splitByChar('/', prefix)[1]), 'RFC 5735 bogon',
          'longer than /24') AS reason
FROM bmp.unicast_rib
WHERE stage IN ('post', 'loc-rib')
  AND (prefix_len = 0
       OR is_bogon(splitByChar('/', prefix)[1])
       OR (prefix_len > 24 AND NOT isIPAddressInRange(splitByChar('/', prefix)[1], '100.64.16.0/21')))
  AND NOT (hasAny(communities, ['64514:666', '65535:666'])
           OR (nexthop = '192.0.2.1' AND prefix_len = 32));
