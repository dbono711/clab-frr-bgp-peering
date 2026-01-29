"""
Metric definitions for the FRR Prometheus exporter.

This module defines:
- `COMMANDS`: the unique vtysh JSON commands to run per container per refresh
- `METRICS`: the metrics to derive from the parsed JSON payloads

To add a metric:
- add a builder function (i.e.; `build_bgp_total_ipv4_unicast_peers`)
- register it in `METRICS`
"""

from dataclasses import dataclass


class MetricBuildError(RuntimeError):
    """
    Raised when a metric builder cannot produce a sample from the parsed JSON.
    """


def as_int(value, *, field):
    """
    Convert a JSON value to int with a helpful error message.
    """
    if isinstance(value, int):
        return value
    try:
        return int(value)
    except Exception as e:
        raise MetricBuildError(f"{field} is not an int: {value!r}") from e


def get_vrf(payload):
    """
    Extract VRF name from a command payload or return a safe default.
    """
    return str(payload.get("vrfName") or "default")


def require_cmd(parsed_by_key, key):
    """
    Fetch a parsed command payload by key and validate it's a JSON object (dict).

    This keeps metric builders short and consistent:
        payload = require_cmd(parsed_by_key, "bgp_ipv4_unicast_summary")
    """
    payload = parsed_by_key.get(key)
    if payload is None:
        raise MetricBuildError(f"missing required command payload: {key}")
    if not isinstance(payload, dict):
        raise MetricBuildError(
            f"command payload is not a JSON object: key={key}, type={type(payload).__name__}"
        )
    return payload


@dataclass(frozen=True)
class CommandSpec:
    """
    One unique `vtysh -c "... json"` command.

    `key` is a stable identifier used by:
    - the runtime (to store parsed payloads in `parsed_by_key`)
    - metric builders (to look up the payload they need)

    `vtysh_cmd` is the exact CLI string passed to vtysh.
    """
    key: str
    vtysh_cmd: str


@dataclass(frozen=True)
class MetricSpec:
    """
    Declarative definition of one Prometheus metric + the code to build it.

    `label_names`:
    - These are the labels *besides* `container`.
    - The runtime prepends `container` automatically for every metric.

    `build_samples(container, parsed_by_key)`:
    - Reads parsed JSON payloads (keyed by CommandSpec.key)
    - Returns one or more samples:
        ([label_value1, label_value2, ...], value)

    Tip:
    - Use `require_cmd(...)` early in builders so failures are explicit and consistent.
    """
    name: str
    help: str
    label_names: list
    build_samples: object


# Commands to scrape once per container per refresh.
COMMANDS = [
    CommandSpec(
        key="bgp_ipv4_unicast_summary",
        vtysh_cmd="show ip bgp ipv4 unicast summary json",
    ),
    # Example for future expansion:
    # CommandSpec(
    #     key="bgp_ipv6_unicast_summary",
    #     vtysh_cmd="show bgp ipv6 unicast summary json",
    # ),
]


def build_bgp_total_ipv4_unicast_peers(parsed_by_key):
    payload = require_cmd(parsed_by_key, "bgp_ipv4_unicast_summary")
    vrf = get_vrf(payload)
    total_peers = as_int(payload.get("totalPeers"), field="totalPeers")
    yield ([vrf], float(total_peers))


# List of all metrics this exporter will expose.
METRICS = [
    MetricSpec(
        name="bgp_total_ipv4_unicast_peers",
        help="Total BGP IPv4 unicast peers",
        label_names=["vrf"],
        build_samples=build_bgp_total_ipv4_unicast_peers,
    ),
]
