"""Main-thread request scheduler enforcing GUI frame-interval pacing, lock backoff, and bounded background draining."""

from collections.abc import Callable, Generator, Mapping
from contextlib import AbstractContextManager, contextmanager, ExitStack
from dataclasses import dataclass, field
import functools
from threading import Event, RLock
from time import monotonic
from types import MappingProxyType
from typing import Final, override, Protocol, Self

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.collections import seq

from rasm.records.faults import Fault, Faults, Outcome

from ...errors import HostReason
from ..rna.paths import root_in

# --- [TYPES] ----------------------------------------------------------------------------


class WorkStep(Protocol):
    """Request the host applies over later passes."""

    def advanced(self) -> Outcome[Option[Self]]:
        """Applies one step, returning the request left to apply, Nothing once done."""


# --- [CONSTANTS] ------------------------------------------------------------------------

DEFAULT_MIN_INTERVAL: Final = 1.0 / 60.0
DEFAULT_BACKOFF: Final = 0.05

# --- [MODELS] ---------------------------------------------------------------------------


@dataclass(frozen=True, slots=True, kw_only=True)
class DeferredWrite:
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

    __slots__ = ("_backoff", "_loaded", "_lock", "_max_background_seconds", "_max_background_steps", "_min_interval", "_on_fault", "_pending", "_scope", "ticked")

    def __init__(
        self,
        on_fault: Callable[[Faults], None],
        /,
        *,
        min_interval: float = DEFAULT_MIN_INTERVAL,
        backoff: float = DEFAULT_BACKOFF,
        max_background_steps: int = 256,
        max_background_seconds: float = 30.0,
    ) -> None:
        """Initializes an empty request queue with configurable pacing and background bounds."""
        self._on_fault = on_fault
        self._min_interval = max(min_interval, DEFAULT_MIN_INTERVAL)
        self._backoff = max(backoff, DEFAULT_BACKOFF)
        self._max_background_steps = max(1, max_background_steps)
        self._max_background_seconds = max(0.0, max_background_seconds)
        self._scope = ExitStack()
        self._pending: list[WorkStep] = []
        self._lock = RLock()

        def ticked() -> float | None:
            """Advances queued work outside locked interfaces or running jobs, backing off cleanly while blocked."""
            if host_blocked():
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
        pause = Event().wait

        def advanced(state: tuple[WorkStep, int]) -> Option[tuple[Outcome[None], Option[tuple[WorkStep, int]]]]:
            work, steps = state
            remaining = deadline - monotonic()
            match (remaining <= 0.0, steps >= self._max_background_steps, host_blocked()):
                case (True, _, _):
                    return stopped(Fault.of(HostReason.LOCKED, work, f"background queue exceeded {self._max_background_seconds:g}s wall-time bound after {steps} steps"))
                case (_, True, _):
                    return stopped(Fault.of(HostReason.LOCKED, work, f"background queue exceeded {steps} steps"))
                case (False, False, True):
                    pause(min(self._backoff, remaining))
                    return Some((Ok(None), Some((work, steps + 1))))
                case (False, False, False):
                    match work.advanced():
                        case Ok(next_step):
                            return Some((Ok(None), next_step.map(lambda held: (held, steps + 1))))
                        case Error(faults):
                            return stopped(faults)

        def stopped(faults: Faults) -> Option[tuple[Outcome[None], Option[tuple[WorkStep, int]]]]:
            return Some((Error(faults), NOTHING))

        return next((outcome for outcome in seq.unfold(lambda state: state.bind(advanced))(Some((request, 0))) if outcome.is_error()), Ok(None))

    @contextmanager
    def deferred[**P](self, write: Callable[P, Outcome[Option[str]]], /) -> Generator[Callable[P, None]]:
        """Scope yielding a callable queueing each distinct argument set of a write returning its undo step name."""
        scope = Event()
        scope.set()

        def called(*args: P.args, **kwargs: P.kwargs) -> None:
            """Queues the write while the scope is open."""
            if scope.is_set():
                result = self.waiting(DeferredWrite(applied=functools.partial(write, *args, **kwargs), scope=scope, call=(write, args, MappingProxyType(kwargs))))
                match result:
                    case Error(faults):
                        self._on_fault(faults)
                    case Ok():
                        return

        with ExitStack() as stack:
            stack.callback(scope.clear)
            yield called


# --- [OPERATIONS] -----------------------------------------------------------------------


def host_blocked() -> bool:
    """Whether the window manager interface is locked or a blocking host job is active."""
    locked = root_in(bpy.types.WindowManager, bpy.context).map(lambda manager: manager.is_interface_locked).default_value(value=False)
    return locked or bpy.app.is_job_running("RENDER") or bpy.app.is_job_running("RENDER_PREVIEW")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Scheduler", "WorkStep"]
