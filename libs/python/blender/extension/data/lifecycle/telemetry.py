"""Scoped extension logs, OTLP spans, and command instrumentation."""

from collections.abc import Callable, Generator
from contextlib import AbstractContextManager, closing, contextmanager, ExitStack
from functools import partial, wraps
import logging
import os
from pathlib import Path
import subprocess
from threading import Lock
from typing import override, Self

import bpy
from expression import NOTHING, Ok, Option
from expression.extra.result import catch
from opentelemetry import trace
from opentelemetry.sdk.environment_variables import OTEL_SDK_DISABLED
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import BatchSpanProcessor
from opentelemetry.semconv.attributes.error_attributes import ERROR_TYPE
from opentelemetry.trace import Status, StatusCode

from rasm.records.faults import Fault, Faults, Outcome, Reason
from rasm.telemetry.entries import logger, unhandled
from rasm.telemetry.export import ManualSpanProcessor, provider
from rasm.telemetry.otlp import Collector
from rasm.telemetry.process import instrumented
from rasm.telemetry.settings import LogSettings

from ...errors import report_level
from .acquisitions import EventListeners

# --- [SERVICES]


class Telemetry(AbstractContextManager["Telemetry"]):
    """Log file and local span provider for one enabled extension."""

    __slots__ = ("_configuration", "_events", "_export", "_extension", "_lock", "_logged", "_resources", "_scope", "_service", "_version", "logger", "logs", "settings", "tracer")

    def __init__(self, package: str, folder: Path, /, *, extension: str, version: str, events: EventListeners | None = None) -> None:
        """Binds log and span identity to the extension user folder and runtime package."""
        self.logs, self._extension, self._service, self._version = folder / "logs", extension, extension, version
        self._scope, self._resources, self._events = ExitStack(), ExitStack(), events or EventListeners()
        self.logger, self.settings, self.tracer = logger(package), LogSettings(), trace.get_tracer(package)
        self._configuration: tuple[LogSettings, Option[Collector], bool] | None = None
        self._export: TracerProvider | None = None
        self._logged: set[str] = set()
        self._lock = Lock()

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

    def _closed(self) -> None:
        self._export, self._configuration = None, None
        self._resources.close()

    def _opened(self, configuration: tuple[LogSettings, Option[Collector], bool], /) -> None:
        settings, collector, _ = configuration
        package = self.logger.name
        with ExitStack() as stack:
            handler = stack.enter_context(closing(settings.handler(self.path, service=self._service, version=self._version)))
            held = provider(self._service, self._version, *(ManualSpanProcessor(target.exporter(), allowed=lambda: bpy.app.online_access) for target in collector.to_list()))
            stack.callback(held.shutdown)
            stack.callback(held.force_flush)
            self._closed()
            stack.callback(self.logger.setLevel, self.logger.level)
            self.logger.setLevel(settings.severity)
            self.logger.addHandler(handler)
            stack.callback(self.logger.removeHandler, handler)
            stack.enter_context(unhandled(self.logger, package))
            self.tracer, self._export = held.get_tracer(package), held
            self.settings, self._configuration = settings, configuration
            self._resources.push(stack.pop_all())

    def configured(self, settings: LogSettings, collector: Option[Collector], /) -> Outcome[None]:
        """Reopens the log and span provider when their active inputs change."""
        online = bpy.app.online_access
        configuration = (settings, collector.filter(lambda _: online), online)
        return Ok(None) if configuration == self._configuration else catch(self._opened, exception=OSError)(configuration).map_error(partial(Fault.of, Reason.UNWRITABLE, self.path))

    @contextmanager
    def commanded(self, command: str, /) -> Generator[None]:
        """Instruments a native CLI invocation under its own service name."""
        previous, service, tracer = self._configuration, self._service, self.tracer
        online = bpy.app.online_access
        collector = previous[1] if previous is not None and online else NOTHING
        disabled = os.environ.get(OTEL_SDK_DISABLED)
        self._closed()
        self._service = command
        try:
            if not online:
                os.environ[OTEL_SDK_DISABLED] = "true"
            with instrumented(
                self.logs,
                service=command,
                version=self._version,
                settings=self.settings,
                scopes=(self.logger.name,),
                span_processors=tuple(BatchSpanProcessor(target.exporter()) for target in collector.to_list()),
            ):
                self.tracer = trace.get_tracer(self.logger.name)
                yield
        finally:
            if disabled is None:
                os.environ.pop(OTEL_SDK_DISABLED, None)
            else:
                os.environ[OTEL_SDK_DISABLED] = disabled
            self._service, self.tracer = service, tracer
            if previous is not None:
                self._opened(previous)

    @property
    def path(self) -> Path:
        """Rotating extension log path."""
        return self.logs / f"{self._extension}.log"

    def handler(self, path: Path, /) -> logging.Handler:
        """Makes a handler for a subprocess log with the active service identity."""
        return self.settings.handler(path, service=self._service, version=self._version)

    # --- [TRACING]

    def spanned[T](self, name: str, operation: Callable[[], Outcome[T]], /) -> Outcome[T]:
        """Runs work in a span and records the first failure."""
        with self.tracer.start_as_current_span(name) as span:

            def failed(faults: Faults, /) -> Faults:
                first = faults[0]
                span.set_status(Status(StatusCode.ERROR, first.message))
                span.set_attribute(ERROR_TYPE, first.reason.name)
                return faults

            return operation().map_error(failed)

    # --- [LOGGING]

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
            self.logger.error("Callback failed", report=report_level(fault), message=message, **detail)

    def settled[T](self, result: Outcome[T], /) -> Option[T]:
        """Returns an optional result and logs any faults."""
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
