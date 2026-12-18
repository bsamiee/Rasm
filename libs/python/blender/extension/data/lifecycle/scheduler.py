"""Main-thread request scheduler enforcing GUI frame-interval pacing, lock backoff, and bounded background draining."""

from collections.abc import Callable, Generator, Mapping
from contextlib import AbstractContextManager, contextmanager, ExitStack
from dataclasses import dataclass, field
import functools
from threading import Event, RLock
from time import monotonic
from types import MappingProxyType
from typing import Final, override, Protocol, Self, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.collections import seq

from rasm.records import Fault, Faults, Outcome

from ...errors import HostReason
from ..rna.paths import root_in

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class WorkStep(Protocol):
    """Request the host applies over later passes."""

    def advanced(self) -> Outcome[Option[Self]]:
        """Applies one step, returning the request left to apply, Nothing once done."""


# --- [CONSTANTS] ------------------------------------------------------------------------

_DEFAULT_MIN_INTERVAL: Final = 1.0 / 60.0
_DEFAULT_BACKOFF: Final = 0.05
_DEFAULT_BACKGROUND_STEPS: Final = 256
_DEFAULT_BACKGROUND_SECONDS: Final = 30.0
_BLOCKING_JOBS: Final[tuple["rna_enums.WmJobTypeItems", ...]] = ("RENDER", "RENDER_PREVIEW")

# --- [MODELS] ---------------------------------------------------------------------------


@dataclass(frozen=True, slots=True, kw_only=True)
class _Write:
    """One deferred write call, equal to another call of the same write and scope with equal arguments, applying nothing once its scope closed."""

    applied: functools.partial[Outcome[Option[str]]] = field(compare=False)
    scope: Event
    call: tuple[object, tuple[object, ...], Mapping[str, object]]

    def advanced(self) -> Outcome[Option[Self]]:
        """Runs the scoped write, pushing its undo step through the first window of GUI sessions."""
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


class Scheduler(AbstractContextManager["Scheduler"]):
    """Main-thread deferred work queue with minimum 60Hz pacing, 0.05s lock/job backoff, and bounded background draining."""

    # --- [STATE]

    __slots__ = (
        "_backoff",
        "_loaded",
        "_lock",
        "_max_background_seconds",
        "_max_background_steps",
        "_min_interval",
        "_on_fault",
        "_pending",
        "_scope",
        "ticked",
    )

    def __init__(
        self,
        on_fault: Callable[[Faults], None],
        /,
        *,
        min_interval: float = _DEFAULT_MIN_INTERVAL,
        backoff: float = _DEFAULT_BACKOFF,
        max_background_steps: int = _DEFAULT_BACKGROUND_STEPS,
        max_background_seconds: float = _DEFAULT_BACKGROUND_SECONDS,
    ) -> None:
        """Initializes an empty request queue with configurable pacing and background bounds."""
        self._on_fault = on_fault
        self._min_interval = max(min_interval, _DEFAULT_MIN_INTERVAL)
        self._backoff = max(backoff, _DEFAULT_BACKOFF)
        self._max_background_steps = max(1, max_background_steps)
        self._max_background_seconds = max(0.0, max_background_seconds)
        self._scope = ExitStack()
        self._pending: list[WorkStep] = []
        self._lock = RLock()

        def ticked() -> float | None:
            """Advances queued work outside locked interfaces or running jobs, backing off cleanly while blocked."""
            if _host_blocked():
                return self._backoff
            with self._lock:
                requests, self._pending[:] = tuple(self._pending), []
                self._pending[:0] = [later for request in requests for later in request.advanced().map_error(self._on_fault).default_value(NOTHING).to_list()]
                return self._min_interval if self._pending else None

        def loaded(*_: object) -> None:
            """Drops queued requests of the file a load replaced."""
            with self._lock:
                self._pending.clear()

        bpy.app.handlers.persistent(loaded)
        self.ticked, self._loaded = ticked, loaded

    # --- [LIFECYCLE]

    @override
    def __enter__(self) -> Self:
        """Clears queued requests across file loads until scope exit."""
        bpy.app.handlers.load_post.append(self._loaded)
        self._scope.callback(bpy.app.handlers.load_post.remove, self._loaded)
        return self

    @override
    def __exit__(self, *_: object) -> None:
        """Drops queued requests, unregisters the queue timer, and removes handlers."""
        with self._lock:
            self._pending.clear()
            if bpy.app.timers.is_registered(self.ticked):
                bpy.app.timers.unregister(self.ticked)
        self._scope.close()

    # --- [QUEUE]

    def queued(self, request: WorkStep, /) -> Outcome[None]:
        """Applies the request's first step, returning its faults, and schedules any remainder."""
        return request.advanced().bind(lambda later: later.map(self.waiting).default_value(Ok(None)))

    def waiting(self, request: WorkStep, /) -> Outcome[None]:
        """Queues request for the next unlocked GUI pass, or drains it within bounded steps and wall time in background mode."""
        match bpy.app.background:
            case True:
                return self._drained(request)
            case False:
                with self._lock:
                    if request not in self._pending:
                        self._pending.append(request)
                    seq.iter(lambda tick: bpy.app.timers.register(tick, first_interval=self._min_interval))(Some(self.ticked).filter(lambda tick: not bpy.app.timers.is_registered(tick)).to_list())
                return Ok(None)

    def _drained(self, request: WorkStep, /) -> Outcome[None]:
        """Drains a request synchronously in background mode, refusing with `HostReason.LOCKED` if blocked past step or wall-time bounds."""
        deadline = monotonic() + self._max_background_seconds
        current: Option[WorkStep] = Some(request)
        steps = 0
        while True:
            match current:
                case Some(work):
                    if steps >= self._max_background_steps or monotonic() >= deadline:
                        fault = Fault.of(HostReason.LOCKED, work, f"background queue exceeded {steps} steps")
                        self._on_fault(fault)
                        return Error(fault)
                    if _host_blocked():
                        steps += 1
                        continue
                    steps += 1
                    match work.advanced():
                        case Ok(later):
                            current = later
                        case Error(faults):
                            self._on_fault(faults)
                            return Error(faults)
                case _:
                    return Ok(None)

    @contextmanager
    def deferred[**P](self, write: Callable[P, Outcome[Option[str]]], /) -> Generator[Callable[P, None]]:
        """Scope yielding a callable queueing each distinct argument set of a write returning its undo step name."""
        scope = Event()
        scope.set()

        def called(*args: P.args, **kwargs: P.kwargs) -> None:
            """Queues the write while the scope is open."""
            if scope.is_set():
                _ = self.waiting(_Write(applied=functools.partial(write, *args, **kwargs), scope=scope, call=(write, args, MappingProxyType(kwargs))))

        with ExitStack() as stack:
            stack.callback(scope.clear)
            yield called


# --- [OPERATIONS] -----------------------------------------------------------------------


def _host_blocked() -> bool:
    """Whether the window manager interface is locked or a blocking host job is active."""
    locked = root_in(bpy.types.WindowManager, bpy.context).map(lambda manager: manager.is_interface_locked).default_value(value=False)
    return locked or any(bpy.app.is_job_running(job) for job in _BLOCKING_JOBS)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Scheduler", "WorkStep"]
