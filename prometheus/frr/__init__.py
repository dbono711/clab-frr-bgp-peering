"""
FRR exporter package.

This package holds the command inventory and metric builders used by the
snapshot-based Prometheus exporter.

Public API:
- `metrics.COMMANDS`: list of CommandSpec entries (unique vtysh commands)
- `metrics.METRICS`: list of MetricSpec entries (metric builders)
"""

from .metrics import COMMANDS, METRICS, CommandSpec, MetricBuildError, MetricSpec

__all__ = [
    "COMMANDS",
    "METRICS",
    "CommandSpec",
    "MetricBuildError",
    "MetricSpec",
]