"""pytest plugin of the `telemetry` extra: each test isolated from process logging, OpenTelemetry globals, and telemetry environment, with exporters quieted on request."""

from collections.abc import Callable, Iterator
import logging
import os
from unittest.mock import patch

from opentelemetry.test.globals_test import reset_logging_globals, reset_metrics_globals, reset_trace_globals
import pytest
import structlog

# --- [CONSTANTS] ------------------------------------------------------------------------

QUIET_OTEL_ENV = {"OTEL_TRACES_EXPORTER": "none", "OTEL_METRICS_EXPORTER": "none", "OTEL_LOGS_EXPORTER": "none", "OTEL_PYTHON_DISABLED_INSTRUMENTATIONS": "system_metrics"}

# --- [OPERATIONS] -----------------------------------------------------------------------


def _reset() -> None:
    structlog.reset_defaults()
    reset_trace_globals()
    reset_metrics_globals()
    reset_logging_globals()


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(autouse=True)
def isolated_telemetry(monkeypatch: pytest.MonkeyPatch) -> Iterator[Callable[[], list[logging.Handler]]]:
    """Runs each test without inherited `OTEL_*`, `TRACEPARENT`, or `BAGGAGE` variables, SDK providers, or structlog configuration, on a copy of the root logger's handlers and level, and restores all of them after it.

    Yields:
        A reader of the root logger's live handler list.
    """
    root = logging.getLogger()
    monkeypatch.setattr(root, "handlers", root.handlers.copy())
    monkeypatch.setattr(root, "level", root.level)
    with patch.dict(os.environ, {name: value for name, value in os.environ.items() if not name.startswith("OTEL_") and name not in {"TRACEPARENT", "BAGGAGE"}}, clear=True):
        _reset()
        yield lambda: root.handlers
        _reset()


@pytest.fixture
def quiet_telemetry(isolated_telemetry: Callable[[], list[logging.Handler]]) -> Callable[[], list[logging.Handler]]:
    """Sets `QUIET_OTEL_ENV` over the isolated environment, so instrumentation the test opens exports nothing and samples no system metrics.

    Returns:
        The reader `isolated_telemetry` yields.
    """
    os.environ.update(QUIET_OTEL_ENV)
    return isolated_telemetry


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["QUIET_OTEL_ENV"]
