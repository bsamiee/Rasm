"""Extension log file under its settings with span export, a background command run as its own program, callback fault logging, report entries of operator faults, and the main-thread queue of requests the host applies while its interface is unlocked."""

from collections import deque
from collections.abc import Callable, Generator, Mapping
from contextlib import AbstractContextManager, closing, contextmanager, ExitStack
from dataclasses import dataclass, field
from enum import StrEnum
import functools
import logging
import os
from pathlib import Path
import subprocess
from threading import Event, RLock
from types import MappingProxyType
from typing import override, Protocol, Self, TYPE_CHECKING

import bpy
from expression import NOTHING, Ok, Option, Some
from expression.collections import Seq, seq
from expression.extra.result import catch
from opentelemetry import trace
from opentelemetry.sdk.environment_variables import OTEL_SDK_DISABLED
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import BatchSpanProcessor
from opentelemetry.semconv._incubating.attributes.process_attributes import PROCESS_EXIT_CODE
from opentelemetry.semconv.attributes.error_attributes import ERROR_TYPE
from opentelemetry.trace import Status, StatusCode

from rasm.records import Fault, Faults, Outcome, Reason
from rasm.telemetry import logger, LogSettings, unhandled
from rasm.telemetry.export import ManualSpanProcessor, provider
from rasm.telemetry.otlp import Collector
from rasm.telemetry.process import instrumented

from .._rna.paths import root_in

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class Pending(Protocol):
    """Request the host applies over later passes."""

    def advanced(self) -> Outcome[Option[Self]]:
        """Applies one step, returning the request left to apply, Nothing once done."""


class Refusal(StrEnum):
    """Host refusals the extension reports, each value the report template of its fault."""

    TAKEN = "{subject} is taken at {member}"
    REQUIRED = "Requires {subject}"
    REFUSED = "{subject} refused edit"
    UNREGISTERED = "Registration of {subject} refused"


# --- [MODELS] ---------------------------------------------------------------------------


@dataclass(frozen=True, slots=True, kw_only=True)
class _Write:
    """One deferred write call, equal to another call of the same write and scope with equal arguments, applying nothing once its scope closed."""

    applied: functools.partial[Outcome[Option[str]]] = field(compare=False)
    scope: Event
    call: tuple[object, tuple[object, ...], Mapping[str, object]]

    def advanced(self) -> Outcome[Option[Self]]:
        """Runs the scoped write, pushing its undo step through the first window of GUI sessions, a timer pass holding no screen."""
        applied = self.applied() if self.scope.is_set() else Ok(NOTHING)
        windows = () if bpy.app.background else tuple(window for manager in root_in(bpy.types.WindowManager, bpy.context).to_list() for window in manager.windows)[:1]
        match applied, windows:
            case Ok(Some(message)), (window,):
                with bpy.context.temp_override(window=window):
                    bpy.ops.ed.undo_push(message=message)
            case _:
                pass
        return applied.map(lambda _: NOTHING)


# --- [SERVICES] -------------------------------------------------------------------------


class Reports(AbstractContextManager["Reports"]):
    """Extension log file, callback fault log, and queued requests, entered first in registration scope.

    `logs` is the folder under the extension's user folder holding its log file `<extension id>.log`, JSON records every Blender session of the extension appends and rotates under one lock.
    The logger binds the stdlib logger named for the extension package and sets no process-wide logging state, so outside the scope its warnings and errors print through stdlib `logging` alone.
    The file opens under default settings and reopens under each `configured` call once preferences are readable.
    Spans come from a tracer provider of the extension alone, so each carries the ids its records and the processes it starts continue, and they export only to the collector a preference names, each send reading `bpy.app.online_access`.
    A background process running one command of the extension records as that command's own program through `commanded`, into the file `<command>.log` of `logs` every process of that command appends to.
    Host facts alone sit here: the extension folder, the preferences a `configured` call reads, `bpy.app.online_access`, and the save and render events that flush spans.
    """

    # --- [STATE]

    __slots__ = (
        "_collector",
        "_export",
        "_extension",
        "_flushed",
        "_loaded",
        "_lock",
        "_logged",
        "_package",
        "_pending",
        "_scope",
        "_service",
        "_telemetry",
        "_version",
        "logger",
        "logs",
        "settings",
        "ticked",
        "tracer",
    )

    def __init__(self, package: str, folder: Path, /, *, extension: str, version: str) -> None:
        """Initializes the empty queue, with the logger writing to the extension's user folder while the scope is open."""
        self._package, self.logs, self._extension, self._version, self._service = package, folder / "logs", extension, version, extension
        self._scope, self._telemetry = ExitStack(), ExitStack()
        self.logger, self.settings = logger(package), LogSettings()
        self.tracer = trace.get_tracer(package)
        self._export: Option[TracerProvider] = NOTHING
        self._collector: Option[Collector] = NOTHING
        self._logged: set[str] = set()
        self._pending: list[Pending] = []
        self._lock = RLock()

        def ticked() -> float | None:
            """Advances each waiting request one step outside a locked interface, the timer pass returning 0.0 while requests remain."""
            match root_in(bpy.types.WindowManager, bpy.context):
                case Some(manager) if manager.is_interface_locked:
                    return 0.0
                case _:
                    with self._lock:
                        requests, self._pending[:] = tuple(self._pending), []
                        self._pending[:0] = [later for request in requests for later in request.advanced().map_error(self.logged).default_value(NOTHING).to_list()]
                        return 0.0 if self._pending else None

        def loaded(*_: object) -> None:
            """Drops requests and logged faults of the file a load replaced, the host having removed the queue timer."""
            with self._lock:
                self._pending.clear()
                self._logged.clear()

        def flushed(*_: object) -> None:
            """Sends ended spans while the user's export preference holds a provider, its processor keeping them while the host refuses online access."""
            seq.iter(lambda held: held.force_flush())(self._export.to_list())

        bpy.app.handlers.persistent(loaded)
        bpy.app.handlers.persistent(flushed)
        self.ticked, self._loaded, self._flushed = ticked, loaded, flushed

    # --- [LIFECYCLE]

    @override
    def __enter__(self) -> Self:
        """Opens the log file, clears queued requests and logged faults after every file load, and flushes export after every save and render, until scope exit, a log folder refusing creation raising `OSError`."""
        self._opened(self.settings, NOTHING)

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
        """Drops queued requests, unregisters the queue timer and handlers, flushes export, and closes the log file."""
        with self._lock:
            self._pending.clear()
            if bpy.app.timers.is_registered(self.ticked):
                bpy.app.timers.unregister(self.ticked)
        self._scope.close()
        self._telemetry.close()

    def _opened(self, settings: LogSettings, collector: Option[Collector], /) -> None:
        """Closes the held log file and export, then opens the log file under the settings, their level on the extension's own logger, and span export to a collector while the host allows online access.

        Exceptions reaching a Python exception hook log where a frame of their traceback belongs to the extension package, the host's and every other extension's left out.
        Spans come from a provider of the extension alone and export on the thread that flushes, the host sharing its process-wide provider with every extension.
        Each flush and the provider's shutdown send only while `bpy.app.online_access` holds at that call, a shutdown offline dropping the spans it holds.
        """
        self._telemetry.close()
        self.logger.setLevel(settings.severity)
        self.settings, self._collector = settings, collector.filter(lambda _: bpy.app.online_access)
        handler = self._telemetry.enter_context(closing(self.handler(self.path)))
        self.logger.addHandler(handler)
        self._telemetry.callback(self.logger.removeHandler, handler)
        self._telemetry.enter_context(unhandled(self.logger, self._package))
        held = provider(self._extension, self._version, *(ManualSpanProcessor(target.exporter(), allowed=lambda: bpy.app.online_access) for target in self._collector.to_list()))
        self.tracer, self._export = held.get_tracer(self._package), Some(held)
        self._telemetry.callback(held.shutdown)
        self._telemetry.callback(self._flushed)

    def configured(self, settings: LogSettings, collector: Option[Collector], /) -> Outcome[None]:
        """Reopens the log file under the settings a user's preferences hold, exporting spans to a collector where the user turned export on.

        Returns:
            Ok, `UNWRITABLE` fault for a log folder refusing creation, the log file closed.
        """
        return catch(self._opened, exception=OSError)(settings, collector).map_error(functools.partial(Fault.of, Reason.UNWRITABLE, self.path))

    @contextmanager
    def commanded(self, command: str, /) -> Generator[None]:
        """Holds a background process running one command of the extension instrumented as the command's own program until the command ends.

        The process is the command's alone, so the process part of `telemetry` takes it whole in place of the extension log.
        The root logger writes every record under the command's name to the file `<command>.log` of `logs`, spans continue the trace context the launcher wrote into the process environment, and unhandled exceptions and fatal errors of any code record there.
        Signals export as the `OTEL_*` variables of the process environment name, spans also to the collector a preference names.
        A host refusing online access sets `OTEL_SDK_DISABLED=true` for the process and each process it starts, so no signal records or sends.

        Yields:
            Nothing, while the process records as the command.
        """
        self._telemetry.close()
        self._service = command
        os.environ.update({OTEL_SDK_DISABLED: "true"} if not bpy.app.online_access else {})
        with instrumented(
            self.logs,
            service=command,
            version=self._version,
            settings=self.settings,
            scopes=(self._package,),
            span_processors=tuple(BatchSpanProcessor(target.exporter()) for target in self._collector.to_list()),
        ):
            self.tracer, self._export = trace.get_tracer(self._package), NOTHING
            yield

    @property
    def path(self) -> Path:
        """Log file of the extension, the one file every session of it appends to."""
        return self.logs / f"{self._extension}.log"

    def handler(self, path: Path, /) -> logging.Handler:
        """Returns the handler writing records to a path under the held settings and the name of the program this process records as, the log file's and each run log's."""
        return self.settings.handler(path, service=self._service, version=self._version)

    # --- [TRACING]

    def spanned[T](self, name: str, operation: Callable[[], Outcome[T]], /) -> Outcome[T]:
        """Runs an operation inside one span of a constant name, failed by the operation's first fault with the fault's reason as `error.type`."""
        with self.tracer.start_as_current_span(name) as span:

            def failed(faults: Faults, /) -> Faults:
                first = faults[0]
                span.set_status(Status(StatusCode.ERROR, first.message))
                span.set_attribute(ERROR_TYPE, first.reason.name)
                return faults

            return operation().map_error(failed)

    # --- [LOGGING]

    def logged(self, faults: tuple[Fault, ...], /) -> None:
        """Logs each distinct fault once per loaded file, a draw body reading the same fault at every redraw, with the exit code and last output lines of a failed process and the exception of any other caught cause."""
        with self._lock:
            fresh = {fault.message: fault for fault in faults if fault.message not in self._logged}
            self._logged.update(fresh)

        def log(fault: Fault, /) -> None:
            cause = fault.cause
            detail = (
                {PROCESS_EXIT_CODE: cause.returncode, "output": cause.output} if isinstance(cause, subprocess.CalledProcessError) else {"exc_info": cause} if isinstance(cause, BaseException) else {}
            )
            self.logger.error("Callback failed", report=_level(fault), message=fault.message, **detail)

        seq.iter(log)(fresh.values())

    def settled[T](self, result: Outcome[T], /) -> Option[T]:
        """Returns Some(value) on success, or Nothing after logging the faults."""
        return result.map_error(self.logged).to_option()

    def faulted[T](self, result: Outcome[T], /) -> None:
        """Logs the faults of a failed result whose value no later read takes."""
        self.logged(result.swap().default_value(()))

    def reported[**P, T](self, callback: Callable[P, Outcome[T]], /) -> Callable[P, Option[T]]:
        """Wraps callback to return Some(value) on success, or Nothing after logging its faults."""

        @functools.wraps(callback)
        def translated(*args: P.args, **kwargs: P.kwargs) -> Option[T]:
            """Logs faults, returning Option."""
            return self.settled(callback(*args, **kwargs))

        return translated

    # --- [QUEUE]

    def queued(self, request: Pending, /) -> Outcome[None]:
        """Applies the request's first step, returning its faults, and leaves the rest to later passes."""
        return request.advanced().map(lambda later: later.map(self.waiting).to_optional())

    def waiting(self, request: Pending, /) -> None:
        """Queues request for the next unlocked pass unless an equal one waits, applying it whole in background mode, where no timer runs."""
        match bpy.app.background:
            case True:
                deque(Seq.unfold(lambda current: current.advanced().map_error(self.logged).default_value(NOTHING).map(lambda later: (None, later)), request), maxlen=0)
            case False:
                with self._lock:
                    match request in self._pending:
                        case False:
                            self._pending.append(request)
                        case True:
                            pass
                    seq.iter(bpy.app.timers.register)(Some(self.ticked).filter(lambda tick: not bpy.app.timers.is_registered(tick)).to_list())

    @contextmanager
    def deferred[**P](self, write: Callable[P, Outcome[Option[str]]], /) -> Generator[Callable[P, None]]:
        """Scope yielding a callable queueing each distinct argument set of a write returning its undo step name, calls applying nothing after exit."""
        scope = Event()
        scope.set()

        def called(*args: P.args, **kwargs: P.kwargs) -> None:
            """Queues the write while the scope is open."""
            match scope.is_set():
                case True:
                    self.waiting(_Write(applied=functools.partial(write, *args, **kwargs), scope=scope, call=(write, args, MappingProxyType(kwargs))))
                case False:
                    pass

        with ExitStack() as stack:
            stack.callback(scope.clear)
            yield called


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [ENTRIES]


def _level(fault: Fault, /) -> "rna_enums.WmReportItems":
    """Returns the report type a fault raises: `ERROR_INVALID_INPUT` for refused input, `ERROR_INVALID_CONTEXT` for unmet requirements, else `ERROR`."""
    match fault.reason:
        case Reason.OUTSIDE | Reason.INVALID | Reason.ABSENT | Refusal.TAKEN:
            return "ERROR_INVALID_INPUT"
        case Refusal.REQUIRED | Reason.UNMET:
            return "ERROR_INVALID_CONTEXT"
        case _:
            return "ERROR"


def rendered(faults: tuple[Fault, ...], /) -> tuple[tuple["rna_enums.WmReportItems", str], ...]:
    """Returns the report type and message of each fault in input order, each reason template translated before its fields fill it."""
    return tuple((_level(fault), fault.filled(bpy.app.translations.pgettext_rpt(fault.reason))) for fault in faults)


# --- [REDRAW]


def redrawn() -> Outcome[Option[str]]:
    """Tags every area of every window for redraw, pushing no undo step."""
    seq.iter(lambda area: area.tag_redraw())(area for manager in root_in(bpy.types.WindowManager, bpy.context).to_list() for window in manager.windows for area in window.screen.areas)
    return Ok(NOTHING)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Pending", "Refusal", "Reports", "redrawn", "rendered"]
