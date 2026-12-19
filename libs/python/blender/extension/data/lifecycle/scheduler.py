"""Main-thread work, bounded headless execution, and deferred writes in their originating context."""

from collections.abc import Callable, Generator, Iterable
from contextlib import AbstractContextManager, contextmanager, ExitStack, nullcontext
from dataclasses import dataclass, field
from functools import partial
from threading import current_thread, Event, Lock, main_thread
from time import monotonic
from typing import override, Protocol, runtime_checkable, Self, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.extra.result import catch

from rasm.records.faults import Fault, Faults, Outcome, Reason

from ...errors import HostReason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class WorkStep(Protocol):
    """One main-thread operation returning its continuation, if any."""

    def advanced(self) -> Outcome[Option[Self]]:
        """Applies one step and returns the remaining work."""


@runtime_checkable
class _Closable(Protocol):
    def close(self) -> None: ...


@dataclass(frozen=True, slots=True)
class _WriteContext:
    window: int
    screen: int
    scene: int
    view_layer: int
    area: int | None
    region: int | None

    @classmethod
    def capture(cls, context: bpy.types.Context, /) -> Self | None:
        match getattr(context, "window", None):
            case bpy.types.Window() as window:
                area, region = context.area, context.region
                return cls(
                    window.as_pointer(),
                    window.screen.session_uid,
                    window.scene.session_uid,
                    window.view_layer.as_pointer(),
                    area.as_pointer() if area else None,
                    region.as_pointer() if area and region else None,
                )
            case _:
                return None

    def override(self) -> bpy.types.ContextTempOverride | None:
        context = bpy.context
        manager = context.window_manager
        window = next((held for held in manager.windows if held.as_pointer() == self.window), None) if manager else None
        match window:
            case bpy.types.Window() if (window.screen.session_uid, window.scene.session_uid, window.view_layer.as_pointer()) == (self.screen, self.scene, self.view_layer):
                area = next((held for areas in (window.screen.areas, window.global_areas) for held in areas if held.as_pointer() == self.area), None)
                region = next((held for held in area.regions if held.as_pointer() == self.region), None) if area else None
                return context.temp_override(window=window, area=area, region=region) if (area is not None or self.area is None) and (region is not None or self.region is None) else None
            case _:
                return None


@dataclass(frozen=True, slots=True, kw_only=True)
class _DeferredWrite:
    call: tuple[object, tuple[object, ...], dict[str, object]]
    context: _WriteContext | None
    scope: Event
    apply: Callable[[], Outcome[Option[str]]] = field(compare=False)
    current: Callable[[], bool] = field(compare=False)
    abandon: Callable[[], None] = field(compare=False)

    def close(self) -> None:
        self.abandon()

    def advanced(self) -> Outcome[Option[Self]]:
        """Runs the write and its undo step in one native context."""
        if not self.scope.is_set():
            self.close()
            return Ok(NOTHING)
        override = nullcontext() if self.context is None else self.context.override()
        if override is None:
            return Error(Fault.of(Reason.ABSENT, "deferred write", member="originating window or editor"))
        with override:
            match self.apply():
                case Ok(Some(message)) if self.context is not None and self.current():
                    return Ok(NOTHING) if bpy.ops.ed.undo_push(message=message) == {"FINISHED"} else Error(Fault.of(HostReason.REFUSED, message, member="undo step"))
                case Ok():
                    return Ok(NOTHING)
                case Error() as error:
                    return error


# --- [OPERATIONS] -----------------------------------------------------------------------


def host_blocked(jobs: "Iterable[rna_enums.WmJobTypeItems]" = ("RENDER", "RENDER_PREVIEW"), /) -> bool:
    """Whether the interface is locked or any of the specified native jobs is running."""
    manager = bpy.context.window_manager
    return bool(manager and manager.is_interface_locked) or any(map(bpy.app.is_job_running, jobs))


def _discarded(requests: Iterable[WorkStep], /) -> tuple[Fault, ...]:
    return tuple(
        fault
        for work in reversed(tuple(requests))
        if isinstance(work, _Closable)
        for fault in catch(work.close, exception=Exception)().map_error(partial(Fault.of, HostReason.REFUSED, type(work).__name__)).swap().default_value(())
    )


def _advanced(request: WorkStep, /) -> Outcome[Option[WorkStep]]:
    return (
        catch(lambda: (request.advanced(),), exception=Exception)()
        .map_error(partial(Fault.of, HostReason.REFUSED, type(request).__name__))
        .bind(lambda held: held[0])
        .map_error(lambda faults: (faults[0], *faults[1:], *_discarded((request,))))
    )


# --- [LIFECYCLE] ------------------------------------------------------------------------


class Scheduler(AbstractContextManager["Scheduler"]):
    """Processes GUI requests on a persistent timer and headless requests on the calling main thread."""

    __slots__ = ("_background", "_backoff", "_blocked", "_generation", "_lock", "_max_background_seconds", "_max_background_steps", "_min_interval", "_on_fault", "_pending", "_scope")

    def __init__(
        self,
        on_fault: Callable[[Faults], None],
        /,
        *,
        blocked: Callable[[], bool] = host_blocked,
        min_interval: float = 1 / 60,
        backoff: float = 0.05,
        max_background_steps: int = 256,
        max_background_seconds: float = 30.0,
    ) -> None:
        """Configures timing, native readiness, and headless work limits."""
        self._on_fault, self._blocked, self._background = on_fault, blocked, bpy.app.background
        self._min_interval, self._backoff = max(min_interval, 0), max(backoff, 0)
        self._max_background_steps, self._max_background_seconds = max_background_steps, max_background_seconds
        self._scope, self._lock = ExitStack(), Lock()
        self._pending: list[WorkStep] = []
        self._generation: object | None = object() if self._background else None

    @override
    def __enter__(self) -> Self:
        """Registers native invalidation events and the GUI main-thread pump."""
        with ExitStack() as stack:
            handlers = bpy.app.handlers

            def reset(*_: object) -> None:
                self._reset(object())

            handlers.persistent(reset)
            for listeners in (handlers.load_post, handlers.undo_post, handlers.redo_post):
                listeners.append(reset)
                stack.callback(listeners.remove, reset)

            if not self._background:
                tick = self._tick
                bpy.app.timers.register(tick, first_interval=self._min_interval, persistent=True)

                def stop() -> None:
                    if bpy.app.timers.is_registered(tick):
                        bpy.app.timers.unregister(tick)

                stack.callback(stop)

            def shutdown(*_: object) -> None:
                self._reset(None)

            handlers.persistent(shutdown)
            handlers.exit_pre.append(shutdown)
            stack.callback(handlers.exit_pre.remove, shutdown)
            stack.callback(self._reset, None)
            self._reset(object())
            self._scope.push(stack.pop_all())
            return self

    @override
    def __exit__(self, *_: object) -> None:
        """Drops pending work and releases the native pump and events."""
        self._scope.close()

    def _reset(self, generation: object | None, /) -> None:
        with self._lock:
            self._generation = generation
            pending, self._pending = self._pending, []
        self._discard(pending)

    def _discard(self, pending: Iterable[WorkStep], /) -> None:
        match _discarded(pending):
            case ():
                pass
            case faults:
                self._on_fault((faults[0], *faults[1:]))

    def _tick(self) -> float:
        """Advances a snapshot while preserving requests queued by other threads or callbacks."""
        with self._lock:
            waiting = self._generation is not None and bool(self._pending)
        if not waiting or self._blocked():
            return self._backoff
        with self._lock:
            generation = self._generation
            requests, self._pending = self._pending, []

        seen: list[WorkStep] = []

        def advance(request: WorkStep) -> Option[WorkStep]:
            if self._generation is not generation:
                self._discard((request,))
                return NOTHING
            if request in seen:
                return NOTHING
            seen.append(request)
            return _advanced(request).map_error(self._on_fault).default_value(NOTHING)

        continued = [work for request in requests for work in advance(request).to_list()]
        with self._lock:
            retained = self._generation is generation
            if retained:
                self._pending[:0] = continued
        if not retained:
            self._discard(continued)
        return self._min_interval

    # --- [WORK]

    def queued(self, request: WorkStep, /) -> Outcome[None]:
        """Applies one ready step on the main thread and queues its continuation."""
        generation = self._generation
        match self._background, current_thread() is main_thread():
            case False, True if generation is not None and not self._blocked():
                return _advanced(request).bind(lambda later: later.map(lambda work: self._waiting(work, generation)).default_value(Ok(None)))
            case _:
                return self._waiting(request, generation)

    def waiting(self, request: WorkStep, /) -> Outcome[None]:
        """Queues work for a GUI timer or runs it synchronously in a headless session."""
        return self._waiting(request, self._generation)

    def _waiting(self, request: WorkStep, generation: object | None, /) -> Outcome[None]:
        with self._lock:
            current = generation is not None and self._generation is generation
            if current and not self._background:
                self._pending.append(request)
                return Ok(None)
            generation = generation if current else None
        if generation is None or (self._background and current_thread() is not main_thread()):
            return Error((Fault.of(HostReason.CANCELLED, type(request).__name__, member="inactive or unavailable scheduler")[0], *_discarded((request,))))
        return self._drained(request, generation)

    def _drained(self, request: WorkStep, generation: object, /) -> Outcome[None]:
        deadline = monotonic() + self._max_background_seconds
        pause = Event().wait
        for _ in range(self._max_background_steps):
            remaining = deadline - monotonic()
            if remaining <= 0 or self._generation is not generation:
                break
            if self._blocked():
                pause(min(self._backoff, remaining))
            else:
                match _advanced(request):
                    case Ok(Some(later)):
                        request = later
                    case Ok():
                        return Ok(None)
                    case Error() as error:
                        return error
        cause = HostReason.LOCKED if self._generation is generation else HostReason.CANCELLED
        return Error((Fault.of(cause, type(request).__name__, member="headless work bounds or file lifetime")[0], *_discarded((request,))))

    @contextmanager
    def deferred[**P](self, write: Callable[P, Outcome[Option[str]]], /, *, abandon: Callable[P, None] | None = None) -> Generator[Callable[P, None]]:
        """Queues equivalent scoped writes once per pass and releases abandoned requests."""
        scope = Event()
        scope.set()

        def called(*args: P.args, **kwargs: P.kwargs) -> None:
            cleanup = ExitStack()
            if abandon is not None:
                cleanup.callback(abandon, *args, **kwargs)
            if not scope.is_set():
                cleanup.close()
                return
            generation = self._generation
            context = _WriteContext.capture(bpy.context) if not self._background and current_thread() is main_thread() else None
            work = _DeferredWrite(
                call=(write, tuple(args), dict(kwargs)), context=context, scope=scope, apply=partial(write, *args, **kwargs), current=lambda: self._generation is generation, abandon=cleanup.close
            )
            match self._waiting(work, generation):
                case Error(faults):
                    self._on_fault(faults)
                case Ok():
                    pass

        try:
            yield called
        finally:
            scope.clear()
