"""Fixtures isolating process logging and OpenTelemetry globals."""

from collections.abc import Iterator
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
def isolated_telemetry(monkeypatch: pytest.MonkeyPatch) -> Iterator[None]:
    """Isolates process logger configuration, SDK providers, and telemetry environment."""
    root = logging.getLogger()
    handlers, level = root.handlers.copy(), root.level
    for name in tuple(os.environ):
        if _telemetry_name(name):
            monkeypatch.delenv(name)
    _reset()
    try:
        yield
    finally:
        for name in tuple(filter(_telemetry_name, os.environ)):
            del os.environ[name]
        root.handlers, root.level = handlers, level
        _reset()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["QUIET_OTEL_ENV"]
