"""Main-thread work and deferred writes in their originating editor."""

from collections.abc import Callable, Generator, Iterable
from contextlib import AbstractContextManager, contextmanager, ExitStack, nullcontext
from dataclasses import dataclass, field
from functools import partial
from itertools import accumulate, chain, takewhile
from threading import current_thread, Event, Lock, main_thread
from time import monotonic
from typing import override, Protocol, runtime_checkable, Self, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.extra.result import catch

from rasm.records.faults import Fault, Faults, Outcome, Reason

from ...errors import attempt, HostReason
from .acquisitions import EventListeners, FILE_CHANGED, FILE_CHANGING, timed

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [WORK]


class WorkStep(Protocol):
    """One main-thread operation returning any continuation."""

    def advanced(self) -> Outcome[Option[Self]]:
        """Advances work and returns any continuation."""


@runtime_checkable
class _Closable(Protocol):
    def close(self) -> None: ...


@dataclass(frozen=True, slots=True)
class _Origin:
    window: int
    screen: int
    scene: int
    view_layer: int
    editor: tuple[int, int] | None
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
                    (area.as_pointer(), (area.spaces.active or area).as_pointer()) if area else None,
                    region.as_pointer() if area and region else None,
                )
            case _:
                return None

    def override(self) -> "bpy.types.ContextTempOverride | None":
        context = bpy.context
        manager = context.window_manager
        window = next((held for held in manager.windows if held.as_pointer() == self.window), None) if manager else None
        if window is None or (window.screen.session_uid, window.scene.session_uid, window.view_layer.as_pointer()) != (self.screen, self.scene, self.view_layer):
            return None
        area = next((held for areas in (window.screen.areas, window.global_areas) for held in areas if (held.as_pointer(), (held.spaces.active or held).as_pointer()) == self.editor), None)
        region = next((held for held in area.regions if held.as_pointer() == self.region), None) if area else None
        return context.temp_override(window=window, area=area, region=region) if (area or self.editor is None) and (region or self.region is None) else None


@dataclass(frozen=True, slots=True, kw_only=True)
class _Write:
    arguments: tuple[tuple[object, ...], dict[str, object]]
    origin: _Origin | None
    scope: Event
    apply: Callable[[], Outcome[Option[str]]] = field(compare=False)
    current: Callable[[], bool] = field(compare=False)
    close: Callable[[], None] = field(compare=False)

    def advanced(self) -> Outcome[Option[Self]]:
        if not self.scope.is_set():
            self.close()
            return Ok(NOTHING)
        match nullcontext() if self.origin is None else self.origin.override():
            case None:
                return Error(Fault.of(Reason.ABSENT, "deferred write", member="originating window or editor"))
            case override:
                with override:
                    match self.apply():
                        case Ok(Some(message)) if self.origin is not None and self.current():
                            return Ok(NOTHING) if bpy.ops.ed.undo_push(message=message) == {"FINISHED"} else Error(Fault.of(HostReason.REFUSED, message, member="undo step"))
                        case Ok():
                            return Ok(NOTHING)
                        case Error() as error:
                            return error


# --- [OPERATIONS]


def host_blocked(jobs: "Iterable[rna_enums.WmJobTypeItems]" = ("RENDER", "RENDER_PREVIEW"), /) -> bool:
    """Whether Blender locks its interface or is running any of the given jobs."""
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
    return attempt(type(request).__name__, request.advanced).bind(lambda result: result).map_error(lambda faults: (faults[0], *faults[1:], *_discarded((request,))))


# --- [LIFECYCLE]


class Scheduler(AbstractContextManager["Scheduler"]):
    """Owns a main-loop queue in the GUI and bounded synchronous work in background."""

    __slots__ = ("_background", "_backoff", "_blocked", "_events", "_lock", "_max_seconds", "_max_steps", "_min_interval", "_on_fault", "_queue", "_scope")

    def __init__(
        self,
        on_fault: Callable[[Faults], None],
        /,
        *,
        events: EventListeners | None = None,
        blocked: Callable[[], bool] = host_blocked,
        min_interval: float = 1 / 60,
        backoff: float = 0.05,
        max_background_steps: int = 256,
        max_background_seconds: float = 30.0,
    ) -> None:
        """Sets native readiness, timer intervals, and background work bounds."""
        self._on_fault, self._blocked, self._background = on_fault, blocked, bpy.app.background
        self._min_interval, self._backoff = max(min_interval, 0), max(backoff, 0)
        self._max_steps, self._max_seconds = max_background_steps, max_background_seconds
        self._events, self._scope, self._lock = events or EventListeners(), ExitStack(), Lock()
        self._queue: list[WorkStep] | None = [] if self._background else None

    @override
    def __enter__(self) -> Self:
        with ExitStack() as stack:
            self._events.attached(stack, lambda *_: self._reset(None), *FILE_CHANGING, bpy.app.handlers.exit_pre)
            self._events.attached(stack, lambda *_: self._reset([]), *FILE_CHANGED)
            if not self._background:
                timed(stack, self._tick, self._min_interval)
            stack.callback(self._reset, None)
            self._reset([])
            self._scope.push(stack.pop_all())
        return self

    @override
    def __exit__(self, *_: object) -> None:
        self._scope.close()

    def _reset(self, queue: list[WorkStep] | None, /) -> None:
        with self._lock:
            pending, self._queue = self._queue, queue
        self._discard(pending or ())

    def _discard(self, pending: Iterable[WorkStep], /) -> None:
        match _discarded(pending):
            case first, *rest:
                self._on_fault((first, *rest))
            case _:
                pass

    def _tick(self) -> float:
        queue = self._queue
        if queue is None or not queue or self._blocked():
            return self._backoff
        with self._lock:
            if self._queue is not queue:
                return self._backoff
            requests = tuple(queue)
            queue.clear()

        def advance(request: WorkStep) -> tuple[WorkStep, ...]:
            if self._queue is not queue:
                self._discard((request,))
                return ()
            return tuple(_advanced(request).map_error(self._on_fault).default_value(NOTHING).to_list())

        continued = tuple(work for index, request in enumerate(requests) if request not in requests[:index] for work in advance(request))
        with self._lock:
            retained = self._queue is queue
            if retained:
                queue[:0] = continued
        self._discard(() if retained else continued)
        return self._min_interval

    def queued(self, request: WorkStep, /) -> Outcome[None]:
        """Applies one ready GUI step immediately on the main thread."""
        queue = self._queue
        if not self._background and current_thread() is main_thread() and queue is not None and not self._blocked() and self._queue is queue:
            return _advanced(request).bind(lambda later: later.map(lambda work: self._submit(work, queue)).default_value(Ok(None)))
        return self._submit(request, queue)

    def waiting(self, request: WorkStep, /) -> Outcome[None]:
        """Queues a GUI step or runs bounded background work on the main thread."""
        return self._submit(request, self._queue)

    def _submit(self, request: WorkStep, queue: list[WorkStep] | None, /) -> Outcome[None]:
        with self._lock:
            active = queue if self._queue is queue else None
            if active is not None and not self._background:
                active.append(request)
                return Ok(None)
        return (
            self._drain(request, active)
            if active is not None and current_thread() is main_thread()
            else Error((*Fault.of(HostReason.CANCELLED, type(request).__name__, member="inactive or unavailable scheduler"), *_discarded((request,))))
        )

    def _drain(self, request: WorkStep, queue: list[WorkStep], /) -> Outcome[None]:
        deadline, pause = monotonic() + self._max_seconds, Event().wait
        periods = takewhile(lambda remaining: remaining > 0 and self._queue is queue, (deadline - monotonic() for _ in range(self._max_steps)))

        def advanced(answer: Outcome[Option[WorkStep]], remaining: float) -> Outcome[Option[WorkStep]]:
            match answer:
                case Ok(Some()) if remaining > 0 and self._queue is queue and self._blocked():
                    pause(min(self._backoff, remaining))
                    return answer
                case Ok(Some(work)) if remaining > 0 and self._queue is queue:
                    return _advanced(work)
                case Ok(Some(work)):
                    cause = HostReason.LOCKED if self._queue is queue else HostReason.CANCELLED
                    return Error((*Fault.of(cause, type(work).__name__, member="headless work bounds or file lifetime"), *_discarded((work,))))
                case _:
                    return answer

        initial: Outcome[Option[WorkStep]] = Ok(Some(request))
        answers: Iterable[Outcome[Option[WorkStep]]] = accumulate(chain(periods, (0.0,)), advanced, initial=initial)
        return next(answer for answer in answers if answer.to_option().bind(lambda work: work).is_none()).map(lambda _: None)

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
            queue = self._queue
            request = _Write(
                arguments=(tuple(args), dict(kwargs)),
                origin=_Origin.capture(bpy.context) if not self._background and current_thread() is main_thread() else None,
                scope=scope,
                apply=partial(write, *args, **kwargs),
                current=lambda: self._queue is queue,
                close=cleanup.close,
            )
            match self._submit(request, queue):
                case Error(faults):
                    self._on_fault(faults)
                case Ok():
                    pass

        try:
            yield called
        finally:
            scope.clear()
