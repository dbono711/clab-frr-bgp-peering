#!/usr/bin/env python3
"""
FRR Prometheus Exporter

- Prometheus scrapes your exporter on a fixed interval (e.g. every 5s).
- Running many `docker exec vtysh -c "show ... json"` commands inside the scrape path
  does not scale; it makes scrapes slow and can exceed Prometheus timeouts.
- This exporter refreshes data in the background and serves the most recent
  results instantly during `/metrics` scrapes.

Design goals:
- Scale to 20-30 unique `show ... json` commands and 100+ derived metrics
- Avoid running expensive `docker exec vtysh` during Prometheus scrape
- Background refresh loop builds an in-memory snapshot every N seconds
- Collector only renders last snapshot
- Each refresh cycle produces a new snapshot.
- If a container fails to scrape in that cycle, FRR-derived metrics for that container
  are NOT emitted from that snapshot (they "drop") until the container recovers.

Operational notes:
- Do NOT use `-it` for docker exec in an exporter; TTY can hang/alter output.
- This exporter assumes it runs on the Docker host and can run `docker exec`.
"""


import argparse
import json
import logging
import subprocess
import threading
import time
from dataclasses import dataclass

from prometheus_client import CollectorRegistry, start_http_server
from prometheus_client.core import GaugeMetricFamily

from frr import COMMANDS, METRICS, MetricBuildError


# Static FRR container names.
CONTAINERS = [
    "clab-frr-bgp-tsp_a_r1",
]


@dataclass(frozen=True)
class Snapshot:
    """
    Immutable "point-in-time" view of all scraped FRR command payloads.

    A new Snapshot is created on each refresh cycle and then atomically swapped in.
    The Prometheus collector only reads the latest Snapshot.

    Semantics:
    - `containers_ok` includes only containers fully scraped during the last cycle.
    - If a container fails during the cycle, it appears only in `containers_failed`
      and FRR-derived metrics for it are omitted from this snapshot.
    """
    created_at: float
    containers_ok: dict
    containers_failed: dict


def _run_docker_exec(container, vtysh_cmd, timeout):
    """
    Runs vtysh inside the given container and returns stdout.

    Raises RuntimeError on failure with stderr context.
    """
    cmd = [
        "docker",
        "exec",
        container,
        "vtysh",
        "-c",
        vtysh_cmd,
    ]

    try:
        proc = subprocess.run(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=timeout,
            check=False,
        )
    except subprocess.TimeoutExpired as e:
        raise RuntimeError(f"docker exec timed out after {timeout}s (cmd={vtysh_cmd!r})") from e
    except FileNotFoundError as e:
        raise RuntimeError("docker CLI not found in PATH") from e

    if proc.returncode != 0:
        stderr = (proc.stderr or "").strip()
        raise RuntimeError(f"docker exec failed (rc={proc.returncode}, cmd={vtysh_cmd!r}): {stderr}")

    output = (proc.stdout or "").strip()
    if not output:
        raise RuntimeError(f"docker exec returned empty stdout (cmd={vtysh_cmd!r})")
    return output


def _loads_json(raw):
    try:
        payload = json.loads(raw)
    except json.JSONDecodeError as e:
        snippet = raw[:512]
        raise RuntimeError(f"failed to parse JSON (first 512 characters): {snippet!r}") from e

    # Allow payload dict or list; metric builders can validate shape.
    if not isinstance(payload, (dict, list)):
        raise RuntimeError(f"expected JSON object/array payload, got {type(payload).__name__}")
    return payload


# SnapshotRefresher is responsible for:
# - Executing each unique command in `COMMANDS` once per container per refresh cycle
# - Parsing JSON output and building a Snapshot object
# - Publishing the latest Snapshot for the Prometheus collector to read
#
# Important: This is intentionally decoupled from Prometheus scrape requests.
# The refresher runs on its own interval, so Prometheus can scrape `/metrics`
# without triggering expensive `docker exec` calls.
#
# Mode A (current): containers are scraped sequentially in the refresher thread.
# This keeps the code simple. If refresh cycles start exceeding the interval,
# you can reintroduce parallelism later.
class SnapshotRefresher:
    """
    Background refresher that builds and publishes the latest Snapshot.

    Threading model:
    - One background thread runs `run_forever()` and periodically calls `refresh_once()`.
    - A lock protects the snapshot pointer so `collect()` can safely read it.

    Failure model ("drop value"):
    - A container is considered failed for the cycle if ANY command fails.
    - Failed containers are excluded from `Snapshot.containers_ok`, so FRR metrics
      for that container disappear until a later successful refresh.
    """

    def __init__(
        self,
        *,
        containers,
        docker_timeout_seconds,
        refresh_interval_seconds,
        stop_event,
    ):
        self.containers = list(containers)
        self.docker_timeout_seconds = docker_timeout_seconds
        self.refresh_interval_seconds = refresh_interval_seconds
        self.stop_event = stop_event

        self._lock = threading.Lock()
        self._snapshot = Snapshot(
            created_at=time.time(),
            containers_ok={},
            containers_failed={c: "not yet scraped" for c in self.containers},
        )

    def get_snapshot(self):
        """
        Returns the most recently published Snapshot.

        This is called by the Prometheus collector on every scrape.
        It must be fast and must not perform any external calls.
        """
        with self._lock:
            return self._snapshot

    def _scrape_one_container(self, container):
        """
        Scrape all commands for a single container and return structured results.

        Returns:
            (container, snapshot_container_or_none, error_or_none)

        Strict/drop semantics:
        - If any command fails, we stop early and treat the container as failed
          for this refresh cycle.
        - This makes failures obvious (all derived metrics for the container drop),
          which is useful for alerting.
        """
        parsed_by_key = {}

        for spec in COMMANDS:
            try:
                raw = _run_docker_exec(container, spec.vtysh_cmd, self.docker_timeout_seconds)
                parsed_by_key[spec.key] = _loads_json(raw)
            except Exception as e:
                return (container, None, f"{type(e).__name__}: {e}")

        return (
            container,
            parsed_by_key,
            None,
        )

    def refresh_once(self):
        """
        Perform one full refresh cycle.

        This is the "expensive" path:
        - runs `docker exec ... vtysh -c ...` for each command per container
        - JSON-parses outputs
        - builds a new Snapshot

        The result is published atomically by `run_forever()` so scrapes always
        see either the old snapshot or the new snapshot (never a half-updated view).
        """
        containers_ok = {}
        containers_failed = {}

        # scrape containers sequentially in the background refresher thread.
        for c in self.containers:
            logging.debug(f"Scraping container {c}")
            container, parsed_by_key, err = self._scrape_one_container(c)
            if err is not None:
                containers_failed[container] = err
            else:
                containers_ok[container] = parsed_by_key

        return Snapshot(
            created_at=time.time(),
            containers_ok=containers_ok,
            containers_failed=containers_failed,
        )

    def run_forever(self):
        """
        Periodically refresh snapshot until stop_event is set.

        This method is intended to run in a dedicated background thread:
        - it wakes up every `refresh_interval_seconds`
        - calls `refresh_once()`
        - swaps in the new Snapshot under a lock

        Prometheus scrapes never call this; they only read the last Snapshot.
        """
        logging.info(
            "snapshot refresher started (interval=%.3fs, containers=%d, commands=%d)",
            self.refresh_interval_seconds,
            len(self.containers),
            len(COMMANDS),
        )

        # Schedule the first refresh immediately, then refresh every `refresh_interval_seconds`.
        # If a shutdown is requested, `stop_event.wait(...)` returns early so we can exit promptly.
        next_deadline = time.time()

        while not self.stop_event.is_set():
            now = time.time()
            if now < next_deadline:
                self.stop_event.wait(timeout=next_deadline - now)
                continue

            try:
                snap = self.refresh_once()
                logging.debug(f"Snapshot: {snap}")
                with self._lock:
                    self._snapshot = snap

                logging.debug(
                    "refresh complete: ok=%d failed=%d",
                    len(snap.containers_ok),
                    len(snap.containers_failed),
                )
            except Exception:
                logging.exception("unexpected error during refresh cycle")
                # In case of unexpected failure, do not change snapshot; try again next interval.
            finally:
                next_deadline = time.time() + self.refresh_interval_seconds


class FrrExporter:
    """
    Prometheus custom collector that renders metrics from the latest Snapshot.

    Key property:
    - `collect()` must be fast and must not block on external systems.
      It should only transform the latest in-memory Snapshot into Prometheus metrics.

    Where metrics come from:
    - Command inventory and metric builders live in `prometheus/frr/metrics.py`:
      - `COMMANDS`: the unique vtysh commands the refresher executes
      - `METRICS`: MetricSpec builders that derive one or more samples from parsed JSON
    """

    def __init__(self, refresher):
        self.refresher = refresher

    def collect(self):
        snap = self.refresher.get_snapshot()
        now = time.time()

        # These should always be present even if all containers fail (useful for alerting).
        snapshot_age = GaugeMetricFamily(
            "frr_exporter_snapshot_age_seconds",
            "Age of the last completed refresh snapshot.",
        )
        snapshot_age.add_metric([], float(now - snap.created_at))

        container_up = GaugeMetricFamily(
            "frr_exporter_container_up",
            "1 if the container was successfully scraped in the last refresh cycle, 0 otherwise.",
            labels=["container"],
        )

        # Build metric families from MetricSpecs once per scrape.
        families = {}
        for spec in METRICS:
            families[spec.name] = GaugeMetricFamily(
                spec.name,
                spec.help,
                labels=["container", *list(spec.label_names)],
            )
        logging.info(f"Build metric families: {families}")

        # Mark container_up for all configured containers to make failures explicit.
        configured = set(self.refresher.containers)
        ok = set(snap.containers_ok.keys())
        for container in sorted(configured):
            container_up.add_metric([container], 1.0 if container in ok else 0.0)

        # Derive metrics for containers in containers_ok.
        for container, parsed_by_key in snap.containers_ok.items():
            for metric in METRICS:
                try:
                    for label_values, value in metric.build_samples(parsed_by_key):
                        families[metric.name].add_metric([container, *list(label_values)], float(value))
                except MetricBuildError as e:
                    # Skip only this metric for this container; container health is tracked separately.
                    logging.info("metric build failed (container=%s metric=%s): %s", container, metric.name, e)

        yield snapshot_age
        yield container_up

        for family in families.values():
            yield family


def main():
    parser = argparse.ArgumentParser(description="FRR Prometheus exporter (snapshot-based)")
    parser.add_argument(
        "--listen",
        default="0.0.0.0",
        help="Listen address (default: 0.0.0.0)",
    )
    parser.add_argument(
        "--port",
        type=int,
        default=8000,
        help="Listen port (default: 8000)",
    )
    parser.add_argument(
        "--docker-timeout",
        type=float,
        default=2,
        help="Per-command docker exec timeout in seconds (default: 2).",
    )
    parser.add_argument(
        "--refresh-interval",
        type=float,
        default=5.0,
        help="Background refresh interval in seconds (default: 5.0).",
    )
    parser.add_argument(
        "--log-level",
        default="INFO",
        help="Logging level (DEBUG, INFO, WARNING, ERROR). Default: INFO",
    )
    args = parser.parse_args()

    log_path = "prometheus/frr/frr_exporter.log"
    file_handler = logging.FileHandler(log_path)
    file_handler.setFormatter(logging.Formatter("%(asctime)s %(levelname)s %(message)s"))

    logging.basicConfig(
        level=getattr(logging, str(args.log_level).upper(), logging.INFO),
        format="%(asctime)s %(levelname)s %(message)s",
        handlers=[file_handler, logging.StreamHandler()],
    )

    if not CONTAINERS:
        raise SystemExit("CONTAINERS list is empty; add containerlab FRR container names")

    if not COMMANDS:
        raise SystemExit("COMMANDS list is empty; add at least one vtysh command spec")

    if not METRICS:
        raise SystemExit("METRICS list is empty; add at least one MetricSpec in prometheus/frr/metrics.py")

    stop_event = threading.Event()
    refresher = SnapshotRefresher(
        containers=CONTAINERS,
        docker_timeout_seconds=float(args.docker_timeout),
        refresh_interval_seconds=float(args.refresh_interval),
        stop_event=stop_event,
    )

    # Start background refresher thread.
    # - Prometheus will scrape `/metrics` frequently (e.g. every 5s).
    # - Scraping FRR requires external calls (docker exec + vtysh) and can be slow/variable.
    # - By refreshing in the background, `/metrics` stays fast and avoids scrape timeouts.
    t = threading.Thread(target=refresher.run_forever, name="snapshot-refresher", daemon=True)
    t.start()

    registry = CollectorRegistry(auto_describe=True)
    registry.register(FrrExporter(refresher))

    start_http_server(port=args.port, addr=args.listen, registry=registry)

    logging.info(
        "listening on http://%s:%d/metrics (refresh_interval=%.3fs, containers=%s, commands=%d)",
        args.listen,
        args.port,
        args.refresh_interval,
        ",".join(CONTAINERS),
        len(COMMANDS),
    )

    # Keep the process alive. Refresh happens in the background thread.
    try:
        while True:
            time.sleep(3600)
    except KeyboardInterrupt:
        logging.info("shutting down")
        stop_event.set()


if __name__ == "__main__":
    main()
