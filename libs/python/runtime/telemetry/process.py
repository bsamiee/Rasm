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

from opentelemetry import context, metrics, propagate, trace
from opentelemetry.distro import OpenTelemetryConfigurator
from opentelemetry.instrumentation.environment_variables import OTEL_PYTHON_DISABLED_INSTRUMENTATIONS
from opentelemetry.logs import get_logger, get_logger_provider
from opentelemetry.metrics import CallbackOptions, Observation
from opentelemetry.propagators._envcarrier import EnvironmentGetter
from opentelemetry.sdk.logs import LoggerProvider, LogRecordProcessor
from opentelemetry.sdk.metrics import MeterProvider
from opentelemetry.sdk.trace import SpanProcessor, TracerProvider
from opentelemetry.semconv._incubating.attributes.cpu_attributes import CPU_MODE, CpuModeValues
from opentelemetry.semconv._incubating.metrics.process_metrics import PROCESS_CPU_TIME, PROCESS_MEMORY_USAGE
import structlog
from structlog.dev import ConsoleRenderer
from structlog.stdlib import add_log_level, BoundLogger, ExtraAdder, LoggerFactory, ProcessorFormatter

from rasm.telemetry._crashes import captured
from rasm.telemetry.entries import logger, PROCESSORS, unhandled
from rasm.telemetry.export import detected
from rasm.telemetry.settings import LogSettings

if sys.platform != "win32":
    import resource

# --- [VALUES] ---------------------------------------------------------------------------

_SDK_NAMESPACE = trace.__name__.partition(".")[0]

# --- [OPERATIONS] -----------------------------------------------------------------------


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
    system_metrics: bool = False,
    release: timedelta = timedelta(milliseconds=500),
) -> Generator[Callable[[LogSettings], None]]:
    """Instrument process loggers, warnings, exceptions, crashes, and OpenTelemetry signals.

    A folder holds the service's rotated log and a crash file per process. A text stream
    receives logs and fatal stack dumps directly. Loggers under `scopes` use the configured
    level, named overrides take precedence, and the remaining loggers inherit `WARNING`.

    OpenTelemetry's configurator reads `OTEL_*` settings, including declarative configuration,
    and attaches trace context from the environment. A stated OTLP endpoint exports each signal
    without a variable or processor choosing its exporter. Configured processors and exporters share
    the resource. Processes using the same folder keep crash dumps up to `settings.files`.
    SDKs installed by the scope shut down concurrently within the shared `release` budget.

    Yields:
        Callable that applies new log levels until exit.
    """
    with _loggers(sink, settings, service, version, scopes) as reload, captured(sink, service, settings.files), ExitStack() as stack:
        readers = (trace.get_tracer_provider, metrics.get_meter_provider, get_logger_provider)
        previous = tuple(read() for read in readers)
        propagator = propagate.get_global_textmap()
        diagnostic = logging.getLogger(_SDK_NAMESPACE)
        level = diagnostic.level
        try:
            OpenTelemetryConfigurator().configure(
                trace_exporter_names=[] if span_processors else _addressed("TRACES"),
                metric_exporter_names=_addressed("METRICS"),
                log_exporter_names=[] if log_record_processors else _addressed("LOGS"),
                resource_attributes=dict(detected(service, version).attributes),
                span_processors=span_processors,
                log_record_processors=log_record_processors,
            )
        finally:
            if propagate.get_global_textmap() is not propagator:
                stack.callback(propagate.set_global_textmap, propagator)
            if diagnostic.level != level:
                stack.callback(diagnostic.setLevel, level)
            shutdowns = (
                provider.shutdown
                for read, before in zip(readers, previous, strict=True)
                if (provider := read()) is not before and isinstance(provider, TracerProvider | MeterProvider | LoggerProvider)
            )
            stack.callback(_shutdown, release, *shutdowns)

        attached = _attach_system_metrics(stack) if system_metrics else False
        meter_provider = metrics.get_meter_provider()
        if not attached and isinstance(meter_provider, MeterProvider) and meter_provider is not previous[1]:
            _observe_process(meter_provider)

        stack.callback(context.detach, context.attach(propagate.extract(os.environ, context.get_current(), getter=EnvironmentGetter())))
        stack.enter_context(unhandled(logger(service)))
        yield reload


def _attach_system_metrics(stack: ExitStack, /) -> bool:
    excluded = set(map(str.strip, os.environ.get(OTEL_PYTHON_DISABLED_INSTRUMENTATIONS, "").split(",")))
    instruments = entry_points(group="opentelemetry_instrumentor", name="system_metrics") if excluded.isdisjoint(("*", "system_metrics")) else ()
    attached = False
    for point in instruments:
        instrumentor = point.load()
        if instrumentor.__new__(instrumentor).is_instrumented_by_opentelemetry:
            attached = True
            continue
        defaults = import_module(point.module)._build_default_config()
        measured = instrumentor(config={metric: labels for metric, labels in defaults.items() if not metric.startswith("system.")})
        measured.instrument()
        if measured.is_instrumented_by_opentelemetry:
            attached = True
            stack.callback(measured.uninstrument)
    return attached


def _observe_process(provider: MeterProvider, /) -> None:
    if sys.platform == "win32":
        return
    scale = 1 if sys.platform == "darwin" else 1024

    def cpu(_options: CallbackOptions, /) -> tuple[Observation, Observation]:
        usage = resource.getrusage(resource.RUSAGE_SELF)
        return Observation(usage.ru_utime, {CPU_MODE: CpuModeValues.USER.value}), Observation(usage.ru_stime, {CPU_MODE: CpuModeValues.SYSTEM.value})

    def memory(_options: CallbackOptions, /) -> tuple[Observation]:
        return (Observation(resource.getrusage(resource.RUSAGE_SELF).ru_maxrss * scale),)

    meter = provider.get_meter(__name__)
    meter.create_observable_counter(PROCESS_CPU_TIME, callbacks=(cpu,), unit="s")
    meter.create_observable_up_down_counter(PROCESS_MEMORY_USAGE, callbacks=(memory,), unit="By")


def _addressed(signal: str, /) -> list[str]:
    def stated(name: str) -> str:
        return os.environ.get(name, "")

    if stated(f"OTEL_{signal}_EXPORTER") or not (stated(f"OTEL_EXPORTER_OTLP_{signal}_ENDPOINT") or stated("OTEL_EXPORTER_OTLP_ENDPOINT")):
        return []
    name = "otlp_proto_grpc" if (stated(f"OTEL_EXPORTER_OTLP_{signal}_PROTOCOL") or stated("OTEL_EXPORTER_OTLP_PROTOCOL")) == "grpc" else "otlp_proto_http"
    return [point.name for point in entry_points(group=f"opentelemetry_{signal.lower()}_exporter", name=name)]


def _shutdown(release: timedelta, /, *shutdowns: Callable[[], None]) -> None:
    threads = tuple(threading.Thread(target=shutdown, daemon=True) for shutdown in shutdowns)
    deadline = monotonic() + release.total_seconds()
    for shutdown, thread in zip(shutdowns, threads, strict=True):
        atexit.unregister(shutdown)
        thread.start()
    for thread in threads:
        thread.join(max(deadline - monotonic(), 0))


@contextmanager
def _loggers(sink: Path | TextIO, settings: LogSettings, service: str, version: str, scopes: Sequence[str], /) -> Generator[Callable[[LogSettings], None]]:
    root = logging.getLogger()
    sdk = logging.Filter(_SDK_NAMESPACE)
    sites: defaultdict[tuple[str, str, int], count[int]] = defaultdict(count)

    with ExitStack() as stack:

        def attach(handler: logging.Handler, /) -> None:
            stack.enter_context(closing(handler))
            root.addHandler(handler)
            stack.callback(root.removeHandler, handler)

        entries = settings.handler(
            sink / f"{service}.log" if isinstance(sink, Path) else sink, service=service, version=version, export=lambda record: None if sdk.filter(record) else get_logger(record.name)
        )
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

        def reload(held: LogSettings, /) -> None:
            levels.close()

            for name, level in (dict.fromkeys(scopes, held.severity) | held.overrides).items():
                target = logging.getLogger(name)
                levels.callback(target.setLevel, target.level)
                target.setLevel(level)

        reload(settings)
        stack.callback(partial(structlog.configure, **structlog.get_config()) if structlog.is_configured() else structlog.reset_defaults)
        stack.callback(logging.setLoggerClass, logging.getLoggerClass())
        structlog.configure(processors=PROCESSORS, wrapper_class=BoundLogger, logger_factory=LoggerFactory(), cache_logger_on_first_use=False)

        warning_hook = warnings.showwarning
        logging.captureWarnings(capture=True)
        if warnings.showwarning is not warning_hook:
            stack.callback(logging.captureWarnings, capture=False)

        yield reload


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["instrumented"]
