"""Scoped extension logs, OTLP spans, and command instrumentation."""

from collections.abc import Callable, Generator
from contextlib import AbstractContextManager, contextmanager, ExitStack
from functools import partial, wraps
import logging
from pathlib import Path
import subprocess
from threading import Lock
from typing import override, Self

import bpy
from expression import NOTHING, Ok, Option
from expression.extra.result import catch
from opentelemetry import trace
from opentelemetry.exporter.otlp.proto.http.trace_exporter import OTLPSpanExporter
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import BatchSpanProcessor

from rasm.addons.registration.acquisitions import EventListeners
from rasm.datablocks.errors import report
from rasm.records.faults import Fault, Outcome, Reason
from rasm.telemetry.logs import logger
from rasm.telemetry.package import instrument_package
from rasm.telemetry.process import instrument_process
from rasm.telemetry.settings import LogSettings
from rasm.telemetry.spans import record_result

# --- [TYPES] ----------------------------------------------------------------------------


class Telemetry(AbstractContextManager["Telemetry"]):
    """Log file and local span provider for one enabled extension."""

    __slots__ = ("_configuration", "_events", "_export", "_lock", "_logged", "_resources", "_scope", "_service", "_version", "logger", "logs", "settings", "tracer")

    def __init__(self, package: str, folder: Path, /, *, extension: str, version: str, events: EventListeners | None = None) -> None:
        """Associate the logger and trace provider with the installed extension."""
        self.logs, self._service, self._version = folder / "logs", extension, version
        self._scope, self._resources, self._events = ExitStack(), ExitStack(), events or EventListeners()
        self.logger, self.settings, self.tracer = logger(package), LogSettings(), trace.get_tracer(package)
        self._configuration: tuple[LogSettings, Option[tuple[str | None, float]], bool] | None = None
        self._export: TracerProvider | None = None
        self._logged: set[str] = set()
        self._lock = Lock()

    @property
    def path(self) -> Path:
        """Rotating log path for the active service."""
        return self.logs / f"{self._service}.log"

    def handler(self, path: Path, /) -> logging.Handler:
        """Makes a handler for a subprocess log with the active service identity."""
        return self.settings.handler(path, service=self._service, version=self._version)

    # --- [LIFECYCLE]

    @override
    def __enter__(self) -> Self:
        handlers = bpy.app.handlers

        def loaded(*_: object) -> None:
            with self._lock:
                self._logged.clear()

        def flushed(*_: object) -> None:
            if self._export is not None:
                self._export.force_flush()

        with ExitStack() as stack:
            stack.callback(self._closed)
            self._opened((self.settings, NOTHING, bpy.app.online_access))
            self._events.attached(stack, loaded, handlers.load_post)
            self._events.attached(stack, flushed, handlers.save_post, handlers.render_complete, handlers.render_cancel)
            self._scope.push(stack.pop_all())
        return self

    @override
    def __exit__(self, *_: object) -> None:
        self._scope.close()

    def _opened(self, configuration: tuple[LogSettings, Option[tuple[str | None, float]], bool], /) -> None:
        settings, collector, _ = configuration
        package, previous = self.logger.name, self._configuration
        self._closed()
        try:
            held = self._resources.enter_context(
                instrument_package(
                    package,
                    self.logs,
                    service=self._service,
                    version=self._version,
                    settings=settings,
                    exporter=collector.starmap(_exporter).to_optional(),
                    export_allowed=lambda: bpy.app.online_access,
                )
            )
        except OSError:
            if previous is not None and previous != configuration:
                self._opened(previous)
            raise
        self.tracer, self._export = held.get_tracer(package), held
        self.settings, self._configuration = settings, configuration

    def _closed(self) -> None:
        self._export, self._configuration = None, None
        self._resources.close()

    def configured(self, settings: LogSettings, collector: Option[tuple[str | None, float]], /) -> Outcome[None]:
        """Reopens the log and span provider when their active inputs change."""
        online = bpy.app.online_access
        configuration = (settings, collector.filter(lambda _: online), online)
        return Ok(None) if configuration == self._configuration else catch(self._opened, exception=OSError)(configuration).map_error(partial(Fault.of, Reason.UNWRITABLE, self.path))

    @contextmanager
    def commanded(self, command: str, /) -> Generator[None]:
        """Instruments a native CLI invocation under its own service name."""
        previous, service, tracer = self._configuration, self._service, self.tracer
        self._service = command
        try:
            if not bpy.app.online_access:
                self._opened((self.settings, NOTHING, False))
                yield
                return
            self._closed()
            collector = previous[1] if previous is not None else NOTHING
            with instrument_process(
                self.logs,
                service=command,
                version=self._version,
                settings=self.settings,
                packages=(self.logger.name,),
                span_processors=tuple(map(BatchSpanProcessor, collector.starmap(_exporter).to_list())),
            ):
                self.tracer = trace.get_tracer(self.logger.name)
                yield
        finally:
            self._service, self.tracer = service, tracer
            if previous is not None:
                self._opened(previous)
            else:
                self._closed()

    # --- [RECORDING]

    def spanned[T](self, name: str, operation: Callable[[], Outcome[T]], /) -> Outcome[T]:
        """Runs work in a span and records the first failure."""
        with self.tracer.start_as_current_span(name) as span:
            return record_result(span, operation())

    def logged(self, faults: tuple[Fault, ...], /) -> None:
        """Logs one occurrence of each fault per loaded file."""
        with self._lock:
            fresh = {message: fault for fault in faults if (message := fault.message) not in self._logged}
            self._logged.update(fresh)

        for message, fault in fresh.items():
            match fault.cause:
                case subprocess.CalledProcessError() as cause:
                    detail = {"returncode": cause.returncode, "output": cause.output}
                case BaseException() as cause:
                    detail = {"exc_info": cause}
                case _:
                    detail = {}
            self.logger.error("Callback failed", report=report(fault)[0], message=message, **detail)

    def settled[T](self, result: Outcome[T], /) -> Option[T]:
        """Log faults and retain only the successful value."""
        self.faulted(result)
        return result.to_option()

    def faulted[T](self, result: Outcome[T], /) -> None:
        """Logs any faults of a result."""
        self.logged(result.swap().default_value(()))

    def reported[**P, T](self, callback: Callable[P, Outcome[T]], /) -> Callable[P, Option[T]]:
        """Adapts a result callback to log faults and return an optional value."""

        @wraps(callback)
        def translated(*args: P.args, **kwargs: P.kwargs) -> Option[T]:
            return self.settled(callback(*args, **kwargs))

        return translated


# --- [OPERATIONS] -----------------------------------------------------------------------


def _exporter(endpoint: str | None, timeout: float) -> OTLPSpanExporter:
    return OTLPSpanExporter(endpoint=endpoint, timeout=timeout)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Telemetry"]
