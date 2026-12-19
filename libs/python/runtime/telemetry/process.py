"""Process-wide instrumentation for command-line entry points."""

import atexit
from collections import defaultdict
from collections.abc import Callable, Generator, Sequence
from contextlib import closing, contextmanager, ExitStack
from datetime import timedelta
from functools import partial
from importlib import import_module
from importlib.metadata import entry_points
from itertools import count
import logging
import os
from pathlib import Path
import sys
import threading
from time import monotonic
from typing import TextIO
import warnings

from expression.collections import seq
from opentelemetry import context, metrics, propagate, trace
from opentelemetry.distro import OpenTelemetryConfigurator
from opentelemetry.instrumentation.environment_variables import OTEL_PYTHON_DISABLED_INSTRUMENTATIONS
from opentelemetry.logs import get_logger, get_logger_provider
from opentelemetry.propagators._envcarrier import EnvironmentGetter
from opentelemetry.sdk.logs import LoggerProvider, LogRecordProcessor
from opentelemetry.sdk.metrics import MeterProvider
from opentelemetry.sdk.trace import SpanProcessor, TracerProvider
import structlog
from structlog.dev import ConsoleRenderer
from structlog.stdlib import add_log_level, BoundLogger, ExtraAdder, LoggerFactory, ProcessorFormatter

from ._crashes import captured
from .entries import PROCESSORS, unhandled
from .export import detected
from .settings import LogSettings

# --- [OPERATIONS] -----------------------------------------------------------------------


def _shutdown(release: timedelta, /, *shutdowns: Callable[[], None]) -> None:
    threads = tuple(threading.Thread(target=shutdown, daemon=True) for shutdown in shutdowns)
    deadline = monotonic() + release.total_seconds()
    seq.iter(atexit.unregister)(shutdowns)
    seq.iter(threading.Thread.start)(threads)
    seq.iter(lambda thread: thread.join(max(deadline - monotonic(), 0)))(threads)


@contextmanager
def _loggers(sink: Path | TextIO, settings: LogSettings, service: str, version: str, scopes: Sequence[str], /) -> Generator[Callable[[LogSettings], None]]:
    root = logging.getLogger()
    sdk = logging.Filter(trace.__name__.partition(".")[0])
    sites: defaultdict[tuple[str, str, int], count[int]] = defaultdict(count)

    def attach(stack: ExitStack, handler: logging.Handler, /) -> None:
        stack.enter_context(closing(handler))
        root.addHandler(handler)
        stack.callback(root.removeHandler, handler)

    with ExitStack() as stack:
        entries = settings.handler(
            sink / f"{service}.log" if isinstance(sink, Path) else sink, service=service, version=version, export=lambda record: None if sdk.filter(record) else get_logger(record.name)
        )
        entries.addFilter(lambda record: not sdk.filter(record) or not next(sites[record.name, record.pathname, record.lineno]))
        attach(stack, entries)
        match sink:
            case Path() if sys.stderr is not None and sys.stderr.isatty():
                console = logging.StreamHandler()
                console.setLevel(logging.WARNING)
                console.addFilter(lambda record: record.name != service and not sdk.filter(record))
                console.setFormatter(ProcessorFormatter(foreign_pre_chain=(ExtraAdder(),), processors=(add_log_level, ProcessorFormatter.remove_processors_meta, ConsoleRenderer(colors=False))))
                attach(stack, console)

        levels = stack.enter_context(ExitStack())

        def reload(held: LogSettings, /) -> None:
            levels.close()

            def apply(row: tuple[str, int], /) -> None:
                name, level = row
                target = logging.getLogger(name)
                levels.callback(target.setLevel, target.level)
                target.setLevel(level)

            seq.iter(apply)(({root.name: logging.WARNING} | dict.fromkeys(scopes, held.severity) | held.overrides).items())

        reload(settings)
        stack.callback(partial(structlog.configure, **structlog.get_config()) if structlog.is_configured() else structlog.reset_defaults)
        stack.callback(logging.setLoggerClass, logging.getLoggerClass())
        structlog.configure(processors=PROCESSORS, wrapper_class=BoundLogger, logger_factory=LoggerFactory(), cache_logger_on_first_use=True)

        warning_hook = warnings.showwarning
        logging.captureWarnings(capture=True)
        if warnings.showwarning is not warning_hook:
            stack.callback(logging.captureWarnings, capture=False)

        yield reload


@contextmanager
def instrumented(
    sink: Path | TextIO,
    /,
    *,
    service: str,
    version: str,
    settings: LogSettings,
    scopes: Sequence[str],
    span_processors: Sequence[SpanProcessor] = (),
    log_record_processors: Sequence[LogRecordProcessor] = (),
    release: timedelta = timedelta(milliseconds=500),
) -> Generator[Callable[[LogSettings], None]]:
    """Instrument process loggers, warnings, exceptions, crashes, and OpenTelemetry signals.

    A folder holds the service's rotated log and a crash file per process. A text stream
    receives logs and fatal stack dumps directly. Loggers under `scopes` use the configured
    level, named overrides take precedence, and the remaining loggers inherit `WARNING`.

    OpenTelemetry's configurator reads `OTEL_*` settings, including declarative configuration,
    and attaches trace context from the environment. Configured processors and exporters share
    the resource. Processes using the same folder keep crash dumps up to `settings.files`.
    SDKs installed by the scope shut down concurrently within the shared `release` budget.

    Yields:
        Callable that applies new log levels until exit.
    """
    with _loggers(sink, settings, service, version, scopes) as reload, captured(sink, service, settings.files), ExitStack() as stack:
        previous = (trace.get_tracer_provider(), metrics.get_meter_provider(), get_logger_provider())
        try:
            OpenTelemetryConfigurator().configure(resource_attributes=dict(detected(service, version).attributes), span_processors=span_processors, log_record_processors=log_record_processors)
        finally:
            current = (trace.get_tracer_provider(), metrics.get_meter_provider(), get_logger_provider())
            stack.callback(
                _shutdown,
                release,
                *(provider.shutdown for provider, before in zip(current, previous, strict=True) if provider is not before and isinstance(provider, TracerProvider | MeterProvider | LoggerProvider)),
            )

        excluded = set(map(str.strip, os.environ.get(OTEL_PYTHON_DISABLED_INSTRUMENTATIONS, "").split(",")))
        for point in (point for point in entry_points(group="opentelemetry_instrumentor", name="system_metrics") if point.name not in excluded):
            measured = point.load()(config={metric: labels for metric, labels in import_module(point.module)._build_default_config().items() if not metric.startswith("system.")})
            if not measured.is_instrumented_by_opentelemetry:
                measured.instrument()
                stack.callback(measured.uninstrument)

        stack.callback(context.detach, context.attach(propagate.extract(os.environ, context.get_current(), getter=EnvironmentGetter())))
        stack.enter_context(unhandled(structlog.stdlib.get_logger(service)))
        yield reload
