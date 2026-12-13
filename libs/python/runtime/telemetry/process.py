"""Process instrumentation for a process entry alone: entries of every logger written to one log, the OpenTelemetry SDK the process environment configures with its release bounded, process and runtime metrics, Python warnings, unhandled exceptions, and fatal errors."""

import atexit
from collections import defaultdict
from collections.abc import Callable, Generator, Sequence
from contextlib import closing, contextmanager, ExitStack
from datetime import timedelta
import faulthandler
from functools import partial
from heapq import nlargest
from importlib import import_module
from importlib.metadata import EntryPoint
from itertools import count
import logging
import os
from pathlib import Path
import re
import sys
import threading
import time
from typing import Final, IO, TextIO

from expression.collections import seq
from opentelemetry import context, metrics, propagate, trace
from opentelemetry.distro import OpenTelemetryConfigurator
from opentelemetry.logs import get_logger, get_logger_provider
from opentelemetry.propagators._envcarrier import EnvironmentGetter
from opentelemetry.sdk.logs import LoggerProvider, LogRecordProcessor
from opentelemetry.sdk.metrics import MeterProvider
from opentelemetry.sdk.trace import SpanProcessor, TracerProvider
from opentelemetry.util._importlib_metadata import entry_points
import portalocker
import structlog
from structlog.dev import ConsoleRenderer
from structlog.stdlib import add_log_level, BoundLogger, ExtraAdder, LoggerFactory, ProcessorFormatter

from ._entries import PROCESSORS, unhandled
from ._settings import LogSettings
from .export import detected

# --- [CONSTANTS] ------------------------------------------------------------------------

_SDK: Final = logging.Filter(trace.__name__.partition(".")[0])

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
    release: timedelta = timedelta(milliseconds=500),
) -> Generator[Callable[[LogSettings], None]]:
    """Holds one process instrumented until scope exit, each part released in reverse and each signal flushed before the log closes, for `release` at most.

    Process-wide state the scope sets and restores: structlog's configuration, the stdlib logger class, the root logger's handlers, and the level of the root logger and of each logger `scopes` and the settings name.
    It routes Python warnings to the `py.warnings` logger, chains the Python exception hooks, and enables the fault handler where none was enabled.
    The root logger writes each structlog entry and `logging` record its logger passes to `sink` as one JSON line, a folder holding the file `<service>.log` every process of the service appends to and rotates under the settings.
    Beside a folder, an interactive standard error shows entries at `WARNING` and above as text, the service's own left to the output its entry point prints.
    Loggers under `scopes` pass the settings' level, loggers the settings' filter names pass theirs, and every other logger passes `WARNING`.
    The SDK configures itself from the process environment as `opentelemetry.distro.OpenTelemetryConfigurator` reads it, and installs the three API providers over the processors passed.
    `OTEL_TRACES_EXPORTER`, `OTEL_METRICS_EXPORTER`, and `OTEL_LOGS_EXPORTER` name each signal's exporters, and `OTEL_SDK_DISABLED=true` leaves every provider recording and sending nothing.
    `OTEL_CONFIG_FILE` names a declarative configuration replacing the variables, the resource, and the processors passed.
    The service name and version are the resource's over `OTEL_SERVICE_NAME` and `OTEL_RESOURCE_ATTRIBUTES`, and exported logs are the entries the log receives.
    Process and runtime metrics of `SystemMetricsInstrumentor` register where its distribution is installed, without its `system.*` instruments, and `OTEL_PYTHON_SYSTEM_METRICS_EXCLUDED_METRICS` drops more.
    Records of the SDK's own loggers reach the log once per call site and are never exported, and never reach the interactive standard error.
    Scope exit shuts the three providers down together, each flushing on its own daemon thread, and waits `release` for them, a collector that is down, slow, or refusing costing the exit no more: a flush still running then ends with the process.
    The trace context a parent wrote into the process environment is current, and unhandled exceptions log under the service's logger.
    Fatal errors dump every thread's stack to the folder's `<service>.<pid>.crash.log`, a file the process alone writes, locks, and removes while empty, or to a stream sink.
    Entry removes the crash logs no running process locks, keeping the newest `settings.files` holding a dump, and a child forked inside the scope dumps to a crash log of its own pid.
    A log folder refusing creation raises `OSError`, an exporter, protocol, or setting the SDK refuses and `OTEL_CONFIG_FILE` without `opentelemetry-configuration` raise `RuntimeError`, and a refused configuration file raises `opentelemetry.configuration.ConfigurationError`.

    Args:
        sink: Log folder, or the stream of a process whose standard error is its log.
        service: Service name of the resource and of each line.
        version: Service version of the resource and of each line.
        settings: Levels and rotation of the log.
        scopes: Root names of the program's own loggers.
        span_processors: Processors receiving every span beside the exporters, an in-memory exporter's for a test.
        log_record_processors: Processors receiving every exported log record beside the exporters.
        release: Longest wait for the final flush of every signal at scope exit.

    Yields:
        Call applying another settings record's levels to the running process, restoring the levels this scope set before it.
    """
    root = logging.getLogger()
    sites: defaultdict[tuple[str, int], count[int]] = defaultdict(count)

    def abandoned(path: Path, /) -> Generator[os.stat_result]:
        with ExitStack() as probed:
            probed.push(lambda _, error, _traceback: isinstance(error, portalocker.AlreadyLocked | FileNotFoundError))
            probe = probed.enter_context(portalocker.Lock(path, "rb", fail_when_locked=True))
            yield os.fstat(probe.fileno())

    def released() -> None:
        providers = (trace.get_tracer_provider(), metrics.get_meter_provider(), get_logger_provider())
        flushes = {held.shutdown: threading.Thread(target=held.shutdown, daemon=True) for held in providers if isinstance(held, TracerProvider | MeterProvider | LoggerProvider)}
        ends = time.monotonic() + release.total_seconds()

        def start(task: tuple[Callable[[], object], threading.Thread], /) -> None:
            shutdown, flush = task
            atexit.unregister(shutdown)
            flush.start()

        seq.iter(start)(flushes.items())
        seq.iter(lambda flush: flush.join(max(ends - time.monotonic(), 0.0)))(flushes.values())
        return logging.getLogger(_SDK.name).addHandler(logging.NullHandler()) if any(map(threading.Thread.is_alive, flushes.values())) else None

    with ExitStack() as stack:
        OpenTelemetryConfigurator().configure(resource_attributes=dict(detected(service, version).attributes), span_processors=span_processors, log_record_processors=log_record_processors)
        provider = get_logger_provider()
        entries = stack.enter_context(
            closing(
                settings.handler(
                    sink / f"{service}.log" if isinstance(sink, Path) else sink,
                    service=service,
                    version=version,
                    export=lambda record: None if _SDK.filter(record) else get_logger(record.name, logger_provider=provider),
                )
            )
        )
        entries.addFilter(lambda record: not _SDK.filter(record) or not next(sites[record.name, record.lineno]))
        stack.callback(root.removeHandler, entries)
        root.addHandler(entries)
        match sink:
            case Path() if sys.stderr.isatty():
                console = logging.StreamHandler()
                console.setLevel(logging.WARNING)
                console.addFilter(lambda record: record.name != service and not _SDK.filter(record))
                console.setFormatter(ProcessorFormatter(foreign_pre_chain=(ExtraAdder(),), processors=(add_log_level, ProcessorFormatter.remove_processors_meta, ConsoleRenderer(colors=False))))
                stack.callback(root.removeHandler, console)
                root.addHandler(console)
            case _:
                pass
        levels = stack.enter_context(ExitStack())

        def reload(held: LogSettings, /) -> None:
            levels.close()

            def leveled(row: tuple[str, int], /) -> None:
                name, level = row
                logger = logging.getLogger(name)
                levels.callback(logger.setLevel, logger.level)
                logger.setLevel(level)

            wanted = {root.name: logging.WARNING, **dict.fromkeys(scopes, held.severity), **held.overrides}
            seq.iter(leveled)(wanted.items())

        reload(settings)
        stack.callback(partial(structlog.configure, **structlog.get_config()) if structlog.is_configured() else structlog.reset_defaults)
        stack.callback(logging.setLoggerClass, logging.getLoggerClass())
        structlog.configure(processors=PROCESSORS, wrapper_class=BoundLogger, logger_factory=LoggerFactory(), cache_logger_on_first_use=True)
        stack.callback(logging.captureWarnings, capture=False)
        logging.captureWarnings(capture=True)
        stack.callback(released)

        def instrument(point: EntryPoint, /) -> None:
            measured = point.load()(config={metric: labels for metric, labels in import_module(point.module)._build_default_config().items() if not metric.startswith("system.")})
            measured.instrument()
            stack.callback(measured.uninstrument)

        seq.iter(instrument)(entry_points(group="opentelemetry_instrumentor", name="system_metrics"))
        stack.callback(context.detach, context.attach(propagate.extract(os.environ, context.get_current(), getter=EnvironmentGetter())))
        dumped: IO[bytes] | TextIO
        match sink:
            case Path() as folder:

                def crashed() -> Path:
                    return folder / f"{service}.{os.getpid()}.crash.log"

                def locked() -> IO[bytes]:
                    return portalocker.Lock(crashed(), "ab", flags=portalocker.LockFlags.EXCLUSIVE).acquire()

                def emptied() -> None:
                    crash = crashed()
                    match crash.stat():
                        case os.stat_result(st_size=0):
                            crash.unlink()
                        case _:
                            pass

                def forked() -> None:
                    return None if dumped.closed else faulthandler.enable(locked())

                named, current = re.compile(rf"{re.escape(service)}\.\d+\.crash\.log"), crashed()
                ended = {path: held for path in folder.iterdir() if named.fullmatch(path.name) and path != current for held in abandoned(path)}
                kept = nlargest(settings.files, (path for path, held in ended.items() if held.st_size), key=lambda path: ended[path].st_mtime_ns)
                seq.iter(lambda path: path.unlink(missing_ok=True))(ended.keys() - kept)
                stack.callback(emptied)
                dumped = stack.enter_context(locked())
                getattr(os, "register_at_fork", lambda **_: None)(after_in_child=forked)
            case _:
                dumped = sink
        stack.callback(faulthandler.enable if faulthandler.is_enabled() else faulthandler.disable)
        faulthandler.enable(dumped)
        stack.enter_context(unhandled(structlog.stdlib.get_logger(service)))
        yield reload


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["instrumented"]
