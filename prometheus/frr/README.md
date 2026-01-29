# FRR Prometheus Exporter

This folder contains the FRR-specific command and metric definitions used by the exporter in `prometheus/frr_exporter.py`.

The exporter is designed for a static containerlab-style lab where:
- you have a fixed list of router containers (e.g. `clab-...`)
- the exporter runs on the Docker host (or somewhere with access to the Docker socket/CLI)
- metrics are scraped by Prometheus on a fixed interval

## Why a snapshot-based exporter?

Prometheus scrapes `/metrics` on a fixed cadence (e.g. every 5s).

Running multiple `docker exec <container> vtysh -c "<show ... json>"` commands *inside* the scrape path does not scale well:
- scrapes become slow and unpredictable
- you can exceed Prometheus scrape timeouts
- you can create load spikes from frequent scrapes

Instead, this exporter:
- refreshes data in the background on its own interval
- publishes a latest in-memory “snapshot”
- serves `/metrics` by rendering that snapshot (fast)

### Drop-value semantics
Each refresh cycle produces a new snapshot.

If a container fails to scrape during that cycle, FRR-derived metrics for that container are **omitted** from the snapshot (they “drop”) until the container recovers on a later refresh. Container health is still visible via `frr_exporter_container_up{container=...}`.

## Runtime components (high-level)

There are three major parts:

1. **`COMMANDS`**
   - the inventory of unique vtysh commands to run per container per refresh
   - defined in `prometheus/frr/metrics.py`

2. **`SnapshotRefresher`** (background thread)
   - executes each command in `COMMANDS` per container
   - parses JSON outputs
   - builds a `Snapshot`
   - atomically swaps in the latest snapshot

3. **`FrrExporter`** (Prometheus custom collector)
   - runs on every `/metrics` scrape
   - reads the latest snapshot
   - converts the snapshot into Prometheus MetricFamily objects
   - MUST remain fast and must not run external commands

## Step-by-step flow (from `main()`)

The exporter entrypoint is `prometheus/frr_exporter.py`.

### 1) Parse args
The exporter parses:
- `--listen`, `--port`
- `--docker-timeout` (per-command timeout)
- `--refresh-interval` (background refresh cadence)
- `--log-level`

### 2) Configure logging (file + console)
Logging is configured to:
- write to `prometheus/frr/frr_exporter.log`
- also log to stdout/stderr

### 3) Validate config
The exporter validates:
- `CONTAINERS` is non-empty (static router container list)
- `COMMANDS` is non-empty (must have at least one vtysh command)
- `METRICS` is non-empty (must have at least one metric definition)

### 4) Create the shutdown signal: `stop_event = threading.Event()`
A `threading.Event` is a thread-safe signal shared between threads.
- `stop_event.is_set()` is checked by the background thread to know when to stop
- `stop_event.wait(timeout=...)` lets the thread sleep *or* wake early on shutdown
- `stop_event.set()` triggers shutdown

### 5) Create the `SnapshotRefresher`
`SnapshotRefresher` holds:
- the container list
- timeouts and refresh interval
- an internal `threading.Lock()` and a pointer to the latest `Snapshot`

It initializes the first snapshot with:
- `containers_ok = {}`
- `containers_failed = {container: "not yet scraped"}`

### 6) Start the background thread
A daemon thread runs `SnapshotRefresher.run_forever()`.

Why:
- all expensive work (docker exec + JSON parsing) happens here
- Prometheus scrapes must remain fast and predictable

### 7) Start the Prometheus HTTP server
A `CollectorRegistry` is created and the custom collector `FrrExporter(refresher)` is registered.

Important clarification:
- `registry.register(FrrExporter(refresher))` does **not** call `collect()` immediately.
- It **registers** the collector so the Prometheus client can call `collect()` automatically later.
- `collect()` is invoked by the Prometheus client **on every `/metrics` scrape** when it generates the response body.

`start_http_server(...)` serves `/metrics`.

### 8) Prometheus scrape path (`collect()`)
On each `/metrics` scrape:
- the collector calls `refresher.get_snapshot()` (fast, in-memory, lock-protected)
- it emits exporter meta metrics:
  - `frr_exporter_snapshot_age_seconds`
  - `frr_exporter_container_up{container=...}`
- it emits FRR metrics defined by `METRICS`:
  - each metric includes `container` as the first label
  - additional labels come from the metric spec (e.g. `vrf`)

**Important:** the collector must not run `docker exec`. It only renders the snapshot.

## Key constructs explained

### `threading.Event()` (`stop_event`)
Used for cooperative shutdown. It is simpler and safer than trying to “kill” a thread.

### `threading.Lock()`
Protects the shared snapshot pointer so refresh updates and scrape reads don’t race.

The refresher does an atomic swap:
- scrapes see either the old or new snapshot, never a partially-updated view

### `@dataclass(frozen=True)`
Used for `Snapshot` and `SnapshotContainer` to create immutable-ish value objects:
- snapshots are built fully, then published
- published snapshots should not be mutated

### `_run_docker_exec(container, vtysh_cmd, timeout)`
Centralizes Docker execution behavior:
- no `-it` (TTY can hang/alter output)
- no `shell=True` (less quoting/injection risk)
- timeouts enforced
- stderr included in errors

## How to extend (add commands + metrics)

All FRR command/metric definitions live in `prometheus/frr/metrics.py`.

### Add a new command
Add a new `CommandSpec` entry to `COMMANDS`, giving it a stable `key`:

- `key`: used to store parsed JSON into `parsed_by_key[key]`
- `vtysh_cmd`: the exact string passed to `vtysh -c`

### Add a new metric
Add a builder function that:
- calls `require_cmd(parsed_by_key, "<command_key>")`
- extracts fields from JSON
- yields one or more samples: `([label_value1, ...], value)`

Then register it in `METRICS` with:
- `name`, `help`
- `label_names` (labels *besides* `container`)
- `build_samples` (your builder function)

#### If your metric depends on a new vtysh command
If your new metric needs JSON output from a vtysh command that is not already being scraped:
1. Add a new `CommandSpec` to `COMMANDS` (so the background refresher actually executes it and stores the parsed JSON under your chosen `key`).
2. Add/register your new metric in `METRICS` and have the builder read the payload via `require_cmd(parsed_by_key, "<your_command_key>")`.

If you only add the metric but forget to add the command to `COMMANDS`, the payload won’t exist in `parsed_by_key`, `require_cmd(...)` will fail, and the exporter will skip emitting that metric for the container (other metrics will still be exported).

### Container label is automatic
Every metric defined in `METRICS` is exposed with `container` as the first label.

Do not include `container` in `label_names`. The runtime prepends it automatically.

## Notes / assumptions

- The exporter must be able to run `docker exec` on the host.
- This is intended for static lab environments (container names are configured in code).
- If you increase the number of commands/containers, prefer increasing `--refresh-interval` or lowering command count rather than pushing work into the scrape path.
