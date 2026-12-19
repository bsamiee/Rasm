"""Isolate test logging and OpenTelemetry state."""

from collections.abc import Callable, Iterator
from contextlib import ExitStack
from functools import partial
import logging
import os
from types import ModuleType
from unittest.mock import patch

from expression.collections import seq
from opentelemetry import context
from opentelemetry.context.context import Context
from opentelemetry.test import globals_test
import pytest
import structlog
from structlog.contextvars import bind_contextvars, clear_contextvars, get_contextvars

# --- [CONSTANTS] ------------------------------------------------------------------------

QUIET_OTEL_ENV = {"OTEL_TRACES_EXPORTER": "none", "OTEL_METRICS_EXPORTER": "none", "OTEL_LOGS_EXPORTER": "none", "OTEL_PYTHON_DISABLED_INSTRUMENTATIONS": "system_metrics"}

# --- [OPERATIONS] -----------------------------------------------------------------------


def isolate_providers(restore: ExitStack, /) -> None:
    """Preserves the provider, registration gate, and proxy replaced by each OpenTelemetry reset helper."""

    def preserve(row: tuple[ModuleType, str, Callable[[], None]], /) -> None:
        api, kind, reset = row
        state = vars(api)
        names = (f"_{kind}_PROVIDER", f"_{kind}_PROVIDER_SET_ONCE", f"_PROXY_{kind}_PROVIDER")
        restore.callback(state.update, {name: state[name] for name in names})
        reset()

    seq.iter(preserve)((
        (globals_test.trace_api, "TRACER", globals_test.reset_trace_globals),
        (globals_test.metrics_api, "METER", globals_test.reset_metrics_globals),
        (globals_test.logging_api, "LOGGER", globals_test.reset_logging_globals),
    ))


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(autouse=True)
def isolated_telemetry() -> Iterator[Callable[[], list[logging.Handler]]]:
    """Runs with fresh OpenTelemetry providers, context, and structlog state, a copy of the root handlers, and no inherited `OTEL_*`, `TRACEPARENT`, or `BAGGAGE` variables.

    Yields:
        A reader of the root logger's live handler list.
    """
    root = logging.getLogger()
    with (
        patch.dict(os.environ, {name: value for name, value in os.environ.items() if not name.startswith("OTEL_") and name not in {"TRACEPARENT", "BAGGAGE"}}, clear=True),
        patch.object(root, "handlers", root.handlers.copy()),
        ExitStack() as restore,
    ):
        restore.callback(root.setLevel, root.level)
        restore.callback(partial(structlog.configure, **structlog.get_config()) if structlog.is_configured() else structlog.reset_defaults)
        restore.callback(bind_contextvars, **get_contextvars())
        restore.callback(clear_contextvars)
        restore.callback(context.detach, context.attach(Context()))
        structlog.reset_defaults()
        clear_contextvars()
        isolate_providers(restore)
        yield lambda: root.handlers


@pytest.fixture
def quiet_telemetry(isolated_telemetry: Callable[[], list[logging.Handler]]) -> Iterator[Callable[[], list[logging.Handler]]]:
    """Sets `QUIET_OTEL_ENV` over the isolated environment, so instrumentation the test opens exports nothing and samples no system metrics.

    Yields:
        The reader `isolated_telemetry` yields.
    """
    with pytest.MonkeyPatch.context() as environment:
        seq.iter(lambda setting: environment.setenv(setting[0], setting[1]))(QUIET_OTEL_ENV.items())
        yield isolated_telemetry


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["QUIET_OTEL_ENV"]
