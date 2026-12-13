"""Fixtures isolating process logging and OpenTelemetry globals."""

from collections import deque
from collections.abc import Callable, Iterator
from contextlib import ExitStack
import logging
import os

from opentelemetry.test.globals_test import reset_logging_globals, reset_metrics_globals, reset_trace_globals
import pytest
import structlog

# --- [CONSTANTS] ------------------------------------------------------------------------

QUIET_OTEL_ENV = {"OTEL_TRACES_EXPORTER": "none", "OTEL_METRICS_EXPORTER": "none", "OTEL_LOGS_EXPORTER": "none", "OTEL_PYTHON_DISABLED_INSTRUMENTATIONS": "system_metrics"}

# --- [OPERATIONS] -----------------------------------------------------------------------


def _telemetry_name(name: str, /) -> bool:
    return name.startswith("OTEL_") or name in {"TRACEPARENT", "BAGGAGE"}


def _reset() -> None:
    structlog.reset_defaults()
    reset_trace_globals()
    reset_metrics_globals()
    reset_logging_globals()


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture
def isolated_telemetry(monkeypatch: pytest.MonkeyPatch) -> Iterator[Callable[[], list[logging.Handler]]]:
    """Isolates process logger configuration, SDK providers, and telemetry environment."""
    root = logging.getLogger()
    handlers, level = root.handlers.copy(), root.level

    def restore() -> None:
        deque(map(os.environ.__delitem__, tuple(filter(_telemetry_name, os.environ))), maxlen=0)
        root.handlers, root.level = handlers, level
        _reset()

    deque(map(monkeypatch.delenv, tuple(filter(_telemetry_name, os.environ))), maxlen=0)
    _reset()
    with ExitStack() as stack:
        stack.callback(restore)
        yield lambda: root.handlers


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["QUIET_OTEL_ENV"]
