#!/usr/bin/env python3
"""
FRR Prometheus Exporter

Notes:
- Do NOT use `-it` for docker exec in an exporter. TTY allocation can hang and/or alter output.
- This exporter scrapes on every Prometheus scrape (no background loop).
"""

from __future__ import annotations

import argparse
import json
import logging
import subprocess
import time
from dataclasses import dataclass
from typing import Any, Dict

from prometheus_client import CollectorRegistry, start_http_server
from prometheus_client.core import GaugeMetricFamily


@dataclass(frozen=True)
class ScrapeResult:
    total_peers: int
    vrf: str


CONTAINERS = [
    "clab-frr-bgp-isp_a_r1",
    "clab-frr-bgp-isp_b_r1",
]


def _run_docker_exec(container: str, vtysh_cmd: str, timeout: float) -> str:
    """
    Runs vtysh inside the given container with the provided command and returns stdout as text.

    Raises RuntimeError on failure with stderr context.
    """
    # Avoid shell=True to reduce quoting/injection issues.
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
        raise RuntimeError(f"docker exec timed out after {timeout}s") from e
    except FileNotFoundError as e:
        raise RuntimeError("docker CLI not found in PATH") from e

    if proc.returncode != 0:
        stderr = (proc.stderr or "").strip()
        raise RuntimeError(f"docker exec failed (rc={proc.returncode}): {stderr}")

    out = (proc.stdout or "").strip()
    if not out:
        raise RuntimeError("docker exec returned empty stdout")
    return out


def _parse_bgp_summary_json(raw: str) -> ScrapeResult:
    """
    Parses the FRR JSON output for `show ip bgp ipv4 unicast summary json`.

    Expects at minimum:
      - vrfName (string) [optional; default 'default']
      - totalPeers (int)
    """
    try:
        payload: Dict[str, Any] = json.loads(raw)
    except json.JSONDecodeError as e:
        # Include a snippet to help debug, but don't dump huge outputs.
        snippet = raw[:4000]
        raise RuntimeError(f"failed to parse JSON (first 4k): {snippet!r}") from e

    vrf = payload.get("vrfName") or "default"

    total_peers = payload.get("totalPeers")
    if total_peers is None:
        raise RuntimeError("JSON missing required key: totalPeers")
    if not isinstance(total_peers, int):
        # Sometimes values can be encoded as strings; handle that defensively.
        try:
            total_peers = int(total_peers)
        except Exception as e:
            raise RuntimeError(f"totalPeers is not an int: {total_peers!r}") from e

    return ScrapeResult(total_peers=total_peers, vrf=str(vrf))


class FrrExporter:
    """
    Custom collector exporting FRR metrics for a static list of containers.
    """

    def __init__(self, containers: list[str], timeout: float) -> None:
        self.containers = containers
        self.timeout = timeout

    def collect(self):
        bgp_total_ipv4_unicast_peers = GaugeMetricFamily(
            "bgp_total_ipv4_unicast_peers",
            "Total configured BGP IPv4 unicast peers as reported by FRR vtysh JSON summary.",
            labels=["container", "vrf"],
        )

        scrape_success = GaugeMetricFamily(
            "frr_exporter_scrape_success",
            "1 if the scrape for a container succeeded, 0 otherwise.",
            labels=["container"],
        )

        scrape_duration = GaugeMetricFamily(
            "frr_exporter_scrape_duration_seconds",
            "Duration of the scrape per container in seconds.",
            labels=["container"],
        )

        for container in self.containers:
            start = time.time()
            success = 0.0

            try:
                raw = _run_docker_exec(
                    container,
                    "show ip bgp ipv4 unicast summary json",
                    self.timeout,
                )
                result = _parse_bgp_summary_json(raw)
                bgp_total_ipv4_unicast_peers.add_metric([container, result.vrf], float(result.total_peers))
                success = 1.0
            except Exception:
                logging.exception("scrape failed (container=%s)", container)
            finally:
                duration = time.time() - start
                scrape_success.add_metric([container], success)
                scrape_duration.add_metric([container], duration)

        yield bgp_total_ipv4_unicast_peers
        yield scrape_success
        yield scrape_duration


def main() -> None:
    parser = argparse.ArgumentParser(description="FRR Prometheus exporter (minimal)")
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
        "--timeout",
        type=float,
        default=4.0,
        help="docker exec timeout in seconds (default: 4.0)",
    )
    args = parser.parse_args()

    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s %(levelname)s %(message)s",
    )

    if not CONTAINERS:
        raise SystemExit("CONTAINERS list is empty; add containerlab router container names")

    registry = CollectorRegistry(auto_describe=True)
    registry.register(FrrExporter(containers=CONTAINERS, timeout=args.timeout))

    # Idiomatic standalone exporter: serve /metrics via start_http_server.
    start_http_server(port=args.port, addr=args.listen, registry=registry)

    logging.info(
        "listening on http://%s:%d/metrics, containers=%s",
        args.listen,
        args.port,
        ",".join(CONTAINERS),
    )

    # Keep the process alive.
    while True:
        time.sleep(3600)


if __name__ == "__main__":
    main()
