"""Extension log rotation, OTLP span export, command instrumentation, and fault logging."""

from collections.abc import Callable, Generator
from contextlib import AbstractContextManager, closing, contextmanager, ExitStack
from functools import partial, wraps
import logging
import os
from pathlib import Path
import subprocess
from threading import RLock
from typing import override, Self

import bpy
from expression import NOTHING, Ok, Option, Some
from expression.collections import seq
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

# --- [SERVICES] -------------------------------------------------------------------------


class Telemetry(AbstractContextManager["Telemetry"]):
    """Extension log file, fault deduplication, and OTLP span export entered first in registration scope.

    `logs` holds `<extension id>.log` under the extension's user folder, appending JSON records under one cross-process lock.
    `configured` reopens the provider when log settings, active collector options, or online access changes.
    """

    # --- [STATE]

    __slots__ = (
        "_collector",
        "_configuration",
        "_export",
        "_extension",
        "_flushed",
        "_loaded",
        "_lock",
        "_logged",
        "_package",
        "_scope",
        "_service",
        "_telemetry",
        "_version",
        "logger",
        "logs",
        "settings",
        "tracer",
    )

    def __init__(self, package: str, folder: Path, /, *, extension: str, version: str) -> None:
        """Initializes unbound logger and tracer state under the extension's user folder."""
        self._package, self.logs, self._extension, self._version, self._service = package, folder / "logs", extension, version, extension
        self._scope, self._telemetry = ExitStack(), ExitStack()
        self.logger, self.settings = logger(package), LogSettings()
        self.tracer = trace.get_tracer(package)
        self._export: Option[TracerProvider] = NOTHING
        self._collector: Option[Collector] = NOTHING
        self._configuration: tuple[LogSettings, Option[Collector], bool] | None = None
        self._logged: set[str] = set()
        self._lock = RLock()

        def loaded(*_: object) -> None:
            """Drops deduplicated fault messages of the file a load replaced."""
            with self._lock:
                self._logged.clear()

        def flushed(*_: object) -> None:
            """Sends ended spans while the user's export preference holds a provider."""
            seq.iter(lambda held: held.force_flush())(self._export.to_list())

        bpy.app.handlers.persistent(loaded)
        bpy.app.handlers.persistent(flushed)
        self._loaded, self._flushed = loaded, flushed

    # --- [LIFECYCLE]

    @override
    def __enter__(self) -> Self:
        """Opens the log file and attaches load/save/render handlers until scope exit."""
        self._opened(self.settings, NOTHING)
        self._configuration = (self.settings, NOTHING, bpy.app.online_access)

        bpy.app.handlers.load_post.append(self._loaded)
        self._scope.callback(bpy.app.handlers.load_post.remove, self._loaded)
        bpy.app.handlers.save_post.append(self._flushed)
        self._scope.callback(bpy.app.handlers.save_post.remove, self._flushed)
        bpy.app.handlers.render_complete.append(self._flushed)
        self._scope.callback(bpy.app.handlers.render_complete.remove, self._flushed)
        bpy.app.handlers.render_cancel.append(self._flushed)
        self._scope.callback(bpy.app.handlers.render_cancel.remove, self._flushed)
        return self

    @override
    def __exit__(self, *_: object) -> None:
        """Unregisters handlers, flushes export, and closes the log file."""
        self._configuration = None
        with self._telemetry:
            self._scope.close()

    def _opened(self, settings: LogSettings, collector: Option[Collector], /) -> None:
        """Installs a replacement log handler and provider."""
        handler = settings.handler(self.path, service=self._service, version=self._version)
        self._telemetry.close()
        self.logger.setLevel(settings.severity)
        self.settings, self._collector = settings, collector
        self._telemetry.enter_context(closing(handler))
        self.logger.addHandler(handler)
        self._telemetry.callback(self.logger.removeHandler, handler)
        self._telemetry.enter_context(unhandled(self.logger, self._package))
        held = provider(self._extension, self._version, *(ManualSpanProcessor(target.exporter(), allowed=lambda: bpy.app.online_access) for target in self._collector.to_list()))
        self.tracer, self._export = held.get_tracer(self._package), Some(held)
        self._telemetry.callback(held.shutdown)
        self._telemetry.callback(self._flushed)

    def configured(self, settings: LogSettings, collector: Option[Collector], /) -> Outcome[None]:
        """Reopens log file and span export only when active settings, collector, or online access changed.

        Returns:
            Ok when unchanged or reopened, `UNWRITABLE` fault when the log folder refuses creation.
        """
        online = bpy.app.online_access
        active = collector.filter(lambda _: online)
        configuration = (settings, active, online)

        def applied() -> None:
            self._opened(settings, active)
            self._configuration = configuration

        return Ok(None) if configuration == self._configuration else catch(applied, exception=OSError)().map_error(partial(Fault.of, Reason.UNWRITABLE, self.path))

    @contextmanager
    def commanded(self, command: str, /) -> Generator[None]:
        """Instruments a background CLI command process under its own program name until the command ends.

        Yields:
            Nothing while the process records as the command.
        """
        previous = self._configuration
        service = self._service
        disabled = os.environ.get(OTEL_SDK_DISABLED)
        self._configuration = None
        self._telemetry.close()
        self._export = NOTHING
        self._service = command
        try:
            os.environ.update({OTEL_SDK_DISABLED: "true"} if not bpy.app.online_access else {})
            with instrumented(
                self.logs,
                service=command,
                version=self._version,
                settings=self.settings,
                scopes=(self._package,),
                span_processors=tuple(BatchSpanProcessor(target.exporter()) for target in self._collector.to_list()),
            ):
                self.tracer = trace.get_tracer(self._package)
                yield
        finally:
            match disabled:
                case str():
                    os.environ[OTEL_SDK_DISABLED] = disabled
                case None:
                    os.environ.pop(OTEL_SDK_DISABLED, None)
            self._service = service
            match previous:
                case (settings, collector, _):
                    self._opened(settings, collector)
                    self._configuration = previous
                case None:
                    pass

    @property
    def path(self) -> Path:
        """Log file of the extension, the one file every session of it appends to."""
        return self.logs / f"{self._extension}.log"

    def handler(self, path: Path, /) -> logging.Handler:
        """Returns the handler writing records to a path under the held settings and active service name."""
        return self.settings.handler(path, service=self._service, version=self._version)

    # --- [TRACING]

    def spanned[T](self, name: str, operation: Callable[[], Outcome[T]], /) -> Outcome[T]:
        """Runs an operation inside one span of a constant name, recording the first fault reason as `error.type`."""
        with self.tracer.start_as_current_span(name) as span:

            def failed(faults: Faults, /) -> Faults:
                first = faults[0]
                span.set_status(Status(StatusCode.ERROR, first.message))
                span.set_attribute(ERROR_TYPE, first.reason.name)
                return faults

            return operation().map_error(failed)

    # --- [LOGGING]

    def logged(self, faults: tuple[Fault, ...], /) -> None:
        """Logs each distinct fault once per loaded file, with process exit code and output or caught exception."""
        with self._lock:
            fresh = {fault.message: fault for fault in faults if fault.message not in self._logged}
            self._logged.update(fresh)

        def log(fault: Fault, /) -> None:
            cause = fault.cause
            detail = {"returncode": cause.returncode, "output": cause.output} if isinstance(cause, subprocess.CalledProcessError) else {"exc_info": cause} if isinstance(cause, BaseException) else {}
            self.logger.error("Callback failed", report=report_level(fault), message=fault.message, **detail)

        seq.iter(log)(fresh.values())

    def settled[T](self, result: Outcome[T], /) -> Option[T]:
        """Returns Some(value) on success, or Nothing after logging faults."""
        return result.map_error(self.logged).to_option()

    def faulted[T](self, result: Outcome[T], /) -> None:
        """Logs faults of a failed result whose value no later read takes."""
        self.logged(result.swap().default_value(()))

    def reported[**P, T](self, callback: Callable[P, Outcome[T]], /) -> Callable[P, Option[T]]:
        """Wraps callback to return Some(value) on success, or Nothing after logging its faults."""

        @wraps(callback)
        def translated(*args: P.args, **kwargs: P.kwargs) -> Option[T]:
            """Logs faults, returning Option."""
            return self.settled(callback(*args, **kwargs))

        return translated
