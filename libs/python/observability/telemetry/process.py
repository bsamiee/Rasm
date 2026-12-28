"""Logs, traces, and metrics of a whole program."""

import atexit
from collections import defaultdict
from collections.abc import Callable, Generator, Iterable, Mapping, Sequence
from contextlib import closing, contextmanager, ExitStack
from datetime import timedelta
from functools import partial
from importlib.metadata import entry_points
from itertools import count
import logging
import os
from pathlib import Path
import sys
import threading
from time import monotonic
from types import MappingProxyType
from typing import Final, TextIO
import warnings

from opentelemetry import context, metrics, propagate, trace
from opentelemetry.distro import OpenTelemetryConfigurator
from opentelemetry.instrumentation.environment_variables import OTEL_PYTHON_DISABLED_INSTRUMENTATIONS
from opentelemetry.logs import get_logger, get_logger_provider
from opentelemetry.propagators._envcarrier import EnvironmentGetter
from opentelemetry.sdk.environment_variables import OTEL_CONFIG_FILE
from opentelemetry.sdk.logs import LoggerProvider, LogRecordProcessor
from opentelemetry.sdk.metrics import MeterProvider
from opentelemetry.sdk.resources import Resource
from opentelemetry.sdk.trace import SpanProcessor, TracerProvider
from opentelemetry.semconv._incubating.attributes.cpu_attributes import CpuModeValues
from opentelemetry.semconv._incubating.metrics.process_metrics import PROCESS_CPU_TIME, PROCESS_MEMORY_USAGE
import structlog
from structlog.dev import ConsoleRenderer
from structlog.stdlib import add_log_level, BoundLogger, ExtraAdder, LoggerFactory, ProcessorFormatter

from rasm.telemetry.crashes import captured
from rasm.telemetry.logs import formatter, leveled, logger, PROCESSORS, unhandled
from rasm.telemetry.package import service_resource
from rasm.telemetry.settings import LogSettings

# --- [VALUES] ---------------------------------------------------------------------------

_SDK_NAMESPACE: Final = trace.__name__.partition(".")[0]
_USAGE: Final[Mapping[str, Sequence[str] | None]] = MappingProxyType({PROCESS_CPU_TIME: (CpuModeValues.USER.value, CpuModeValues.SYSTEM.value), PROCESS_MEMORY_USAGE: None})

# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def instrument_process(
    sink: Path | TextIO,
    /,
    *,
    service: str,
    version: str = "",
    settings: LogSettings | None = None,
    packages: Iterable[str] = (),
    export: bool = True,
    span_processors: Sequence[SpanProcessor] = (),
    log_record_processors: Sequence[LogRecordProcessor] = (),
    metrics: Mapping[str, Sequence[str] | None] = _USAGE,
    shutdown_timeout: timedelta = timedelta(seconds=2),
) -> Generator[Callable[[LogSettings], None]]:
    """Records the log, spans, metrics, warnings, exceptions, and crashes of the running program.

    A folder holds `<service>.log` and, for a process that dies in native code, `<service>.<pid>.crash.log`. A text stream receives both directly.
    Processes on any number of machines can share the folder. An entry its drive refuses goes to standard error, and the program runs on.
    Beside a folder, a terminal on standard error shows each warning of another logger than the service's.
    `OTEL_*` variables configure export, declarative configuration included. An OTLP endpoint alone exports every signal without a processor given here or an exporter variable of its own.
    Spans take the trace context of the environment as parent. Leaving restores every logger, hook, and level, and shuts the providers down side by side.
    Entry raises `OSError` for a folder or file that refuses writing, `RuntimeError` for an exporter a variable names and nobody installed, and `ValueError` for a setting out of bounds.

    Args:
        sink: Folder of the log and crash files, created where missing, or an open stream.
        service: Service name of each signal, the name of the log file, and a logger logging at the settings' level.
        version: Service version of each signal.
        settings: Levels and rotation of the log. The `LOG_*` variables decide when omitted.
        packages: Further loggers logging at the settings' level. Every logger named nowhere logs from `WARNING`.
        export: Whether signals can leave the process. Without it no variable and no processor given here applies, and spans still give log lines and child processes their ids.
        span_processors: Processors receiving spans in place of the endpoint's exporter.
        log_record_processors: Processors receiving log records in place of the endpoint's exporter.
        metrics: Metrics of the process an exporter receives, in the configuration `SystemMetricsInstrumentor` takes. CPU time and memory by default.
        shutdown_timeout: Longest wait for the last export, the only one of a program that ends within seconds, whose span the work it started elsewhere hangs on.

    Yields:
        Call taking other settings, whose levels apply until the scope ends.
    """
    chosen, log = LogSettings() if settings is None else settings, logger(service)
    with _loggers(sink, chosen, service, version, packages) as apply, captured(sink, service, chosen.files), ExitStack() as stack:
        if _providers(stack, service_resource(service, version), span_processors, log_record_processors, shutdown_timeout, export=export):
            _measure(stack, metrics)
        stack.callback(context.detach, context.attach(propagate.extract(os.environ, context.get_current(), getter=EnvironmentGetter())))
        stack.enter_context(unhandled(log))
        chosen.warn_unknown(logger(__name__))
        yield apply


# --- [SIGNALS]


def _providers(
    stack: ExitStack, resource: Resource, span_processors: Sequence[SpanProcessor], log_record_processors: Sequence[LogRecordProcessor], shutdown_timeout: timedelta, /, *, export: bool
) -> bool:
    """Installs the providers the environment configures until the stack closes, and tells whether one exports metrics."""
    readers = (trace.get_tracer_provider, metrics.get_meter_provider, get_logger_provider)
    previous = tuple(read() for read in readers)
    propagator, diagnostic = propagate.get_global_textmap(), logging.getLogger(_SDK_NAMESPACE)
    level = diagnostic.level
    exported = _endpoint_exporters("METRICS") if export else []
    try:
        if export:
            OpenTelemetryConfigurator().configure(
                trace_exporter_names=[] if span_processors else _endpoint_exporters("TRACES"),
                metric_exporter_names=exported,
                log_exporter_names=[] if log_record_processors else _endpoint_exporters("LOGS"),
                resource_attributes=dict(resource.attributes),
                span_processors=span_processors,
                log_record_processors=log_record_processors,
            )
        else:
            trace.set_tracer_provider(TracerProvider(resource=resource))
    finally:
        if propagate.get_global_textmap() is not propagator:
            stack.callback(propagate.set_global_textmap, propagator)
        if diagnostic.level != level:
            stack.callback(diagnostic.setLevel, level)
        installed = (read() for read, before in zip(readers, previous, strict=True) if read() is not before)
        stack.callback(_shutdown, shutdown_timeout, *(provider.shutdown for provider in installed if isinstance(provider, TracerProvider | MeterProvider | LoggerProvider)))
    return export and (bool(exported) or _stated("OTEL_METRICS_EXPORTER") not in {"", "none"} or bool(_stated(OTEL_CONFIG_FILE)))


def _stated(name: str, /) -> str:
    return os.environ.get(name, "").strip()


def _endpoint_exporters(signal: str, /) -> list[str]:
    """Names the exporter of a stated OTLP endpoint where no variable chooses one, and warns where it is not installed."""
    if _stated(f"OTEL_{signal}_EXPORTER") or not (_stated(f"OTEL_EXPORTER_OTLP_{signal}_ENDPOINT") or _stated("OTEL_EXPORTER_OTLP_ENDPOINT")):
        return []
    name = "otlp_proto_grpc" if (_stated(f"OTEL_EXPORTER_OTLP_{signal}_PROTOCOL") or _stated("OTEL_EXPORTER_OTLP_PROTOCOL")) == "grpc" else "otlp_proto_http"
    installed = [point.name for point in entry_points(group=f"opentelemetry_{signal.lower()}_exporter", name=name)]
    if not installed:
        logger(__name__).warning("Exporter not installed", signal=signal.lower(), exporter=name)
    return installed


def _measure(stack: ExitStack, chosen: Mapping[str, Sequence[str] | None], /) -> None:
    excluded = frozenset(map(str.strip, _stated(OTEL_PYTHON_DISABLED_INSTRUMENTATIONS).split(",")))
    for point in entry_points(group="opentelemetry_instrumentor", name="system_metrics") if excluded.isdisjoint(("*", "system_metrics")) else ():
        kind = point.load()
        if not kind.__new__(kind).is_instrumented_by_opentelemetry:
            instrumentor = kind(config={metric: None if labels is None else list(labels) for metric, labels in chosen.items()})
            instrumentor.instrument()
            stack.callback(instrumentor.uninstrument)


def _shutdown(timeout: timedelta, /, *shutdowns: Callable[[], None]) -> None:
    threads = tuple(threading.Thread(target=shutdown, daemon=True) for shutdown in shutdowns)
    deadline = monotonic() + timeout.total_seconds()
    for shutdown, thread in zip(shutdowns, threads, strict=True):
        atexit.unregister(shutdown)
        thread.start()
    for thread in threads:
        thread.join(max(deadline - monotonic(), 0))


# --- [LOGGERS]


@contextmanager
def _loggers(sink: Path | TextIO, settings: LogSettings, service: str, version: str, packages: Iterable[str], /) -> Generator[Callable[[LogSettings], None]]:
    root, own = logging.getLogger(), (service, *packages)
    sdk = logging.Filter(_SDK_NAMESPACE)
    sites: defaultdict[tuple[str, str, int], count[int]] = defaultdict(count)

    with ExitStack() as stack:

        def attach(handler: logging.Handler, /) -> None:
            stack.enter_context(closing(handler))
            root.addHandler(handler)
            stack.callback(root.removeHandler, handler)

        entries = settings.handler(sink / f"{service}.log" if isinstance(sink, Path) else sink, service=service, version=version)
        entries.setFormatter(formatter(service=service, version=version, export=lambda record: None if sdk.filter(record) else get_logger(record.name)))
        entries.addFilter(lambda record: not sdk.filter(record) or not next(sites[record.name, record.pathname, record.lineno]))
        attach(entries)
        if isinstance(sink, Path) and (stderr := sys.stderr) is not None and stderr.isatty():
            console = logging.StreamHandler(stderr)
            console.setLevel(logging.WARNING)
            console.addFilter(lambda record: record.name != service and not sdk.filter(record))
            console.setFormatter(ProcessorFormatter(foreign_pre_chain=(ExtraAdder(),), processors=(add_log_level, ProcessorFormatter.remove_processors_meta, ConsoleRenderer(colors=False))))
            attach(console)

        stack.callback(root.setLevel, root.level)
        root.setLevel(logging.WARNING)
        levels = stack.enter_context(ExitStack())

        def apply(chosen: LogSettings, /) -> None:
            levels.close()
            levels.enter_context(leveled(chosen.levels(*own)))

        apply(settings)
        stack.callback(partial(structlog.configure, **structlog.get_config()) if structlog.is_configured() else structlog.reset_defaults)
        stack.callback(logging.setLoggerClass, logging.getLoggerClass())
        structlog.configure(processors=PROCESSORS, wrapper_class=BoundLogger, logger_factory=LoggerFactory(), cache_logger_on_first_use=False)

        warning_hook = warnings.showwarning
        logging.captureWarnings(capture=True)
        if warnings.showwarning is not warning_hook:
            stack.callback(logging.captureWarnings, capture=False)

        yield apply


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["instrument_process"]
