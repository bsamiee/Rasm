"""Main-thread work and deferred writes in their originating editor."""

from collections.abc import Callable, Generator, Iterable
from contextlib import AbstractContextManager, contextmanager, ExitStack, nullcontext
from dataclasses import dataclass, field
from functools import partial
from itertools import accumulate, chain
from threading import current_thread, Event, Lock, main_thread
from time import monotonic
from typing import override, Protocol, runtime_checkable, Self, TYPE_CHECKING

import bpy
from expression import Error, identity, NOTHING, Ok, Option, Some

from rasm.addons.registration.acquisitions import EventListeners, FILE_CHANGED, FILE_CHANGING, timed
from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.records.faults import Fault, Faults, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class WorkStep(Protocol):
    """One main-thread operation returning any continuation."""

    def advanced(self) -> Outcome[Option[Self]]:
        """Advances work and returns any continuation."""


@runtime_checkable
class _Closable(Protocol):
    def close(self) -> None: ...


@dataclass(frozen=True, slots=True)
class Origin:
    """Window, scene, view layer, and editor identity for deferred Blender work."""

    window: int
    screen: int
    scene: int
    view_layer: int
    editor: tuple[int, int] | None
    region: int | None

    @classmethod
    def capture(cls, context: bpy.types.Context, /) -> Self | None:
        """Remember the active window, editor and region without retaining native pointers to their data."""
        window = getattr(context, "window", None)
        if not isinstance(window, bpy.types.Window):
            return None
        area, region = context.area, context.region
        return cls(
            window.as_pointer(),
            window.screen.session_uid,
            window.scene.session_uid,
            window.view_layer.as_pointer(),
            (area.as_pointer(), (area.spaces.active or area).as_pointer()) if area else None,
            region.as_pointer() if area and region else None,
        )

    def override(self) -> "bpy.types.ContextTempOverride | None":
        """Reopen the captured context while its scene, editor and region still match."""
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
    origin: Origin | None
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
                    answer = self.apply()
                    match answer:
                        case Ok(Some(message)) if self.origin is not None and self.current():
                            return Ok(NOTHING) if bpy.ops.ed.undo_push(message=message) == {"FINISHED"} else Error(Fault.of(BlenderReason.REFUSED, message, member="undo step"))
                        case _:
                            return answer.map(lambda _: NOTHING)


def host_blocked(jobs: "Iterable[rna_enums.WmJobTypeItems]" = ("RENDER", "RENDER_PREVIEW"), /) -> bool:
    """Whether Blender locks its interface or is running any of the given jobs."""
    return _interface_locked() or any(map(bpy.app.is_job_running, jobs))


class Scheduler(AbstractContextManager["Scheduler"]):
    """Owns a main-loop queue in the GUI and bounded synchronous work in background, refused while the operation that reached it locks the interface."""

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
        if faults := _discarded(pending):
            self._on_fault((faults[0], *faults[1:]))

    def _tick(self) -> float:
        queue = self._queue
        if queue is None or not queue or self._blocked():
            return self._backoff
        with self._lock:
            if self._queue is not queue:
                return self._backoff
            requests = tuple(queue)
            queue.clear()

        def advance(request: WorkStep) -> Option[WorkStep]:
            if self._queue is not queue:
                self._discard((request,))
                return NOTHING
            return _advanced(request).map_error(self._on_fault).default_value(NOTHING)

        continued = tuple(work for index, request in enumerate(requests) if requests.index(request) == index for work in advance(request).to_list())
        with self._lock:
            if self._queue is queue:
                queue[:0] = continued
                return self._min_interval
        self._discard(continued)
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
        return self._drain(request, active) if active is not None and current_thread() is main_thread() else _refused(request, BlenderReason.CANCELLED, "inactive or unavailable scheduler")

    def _drain(self, request: WorkStep, queue: list[WorkStep], /) -> Outcome[None]:
        deadline, pause = monotonic() + self._max_seconds, Event().wait
        periods = (deadline - monotonic() for _ in range(self._max_steps))

        def advanced(answer: Outcome[Option[WorkStep]], remaining: float) -> Outcome[Option[WorkStep]]:
            match answer:
                case Ok(Some(work)):
                    active = self._queue is queue
                    if not active or remaining <= 0 or _interface_locked():
                        return _refused(work, BlenderReason.LOCKED if active else BlenderReason.CANCELLED, "headless work bounds or file lifetime")
                    if self._blocked():
                        pause(min(self._backoff, remaining))
                        return answer
                    return _advanced(work)
                case _:
                    return answer

        initial: Outcome[Option[WorkStep]] = Ok(Some(request))
        answers: Iterable[Outcome[Option[WorkStep]]] = accumulate(chain(periods, (0.0,)), advanced, initial=initial)
        return next(answer for answer in answers if answer.to_option().bind(lambda work: work).is_none()).map(lambda _: None)

    def origin(self) -> Origin | None:
        """Captures the current editor on Blender's GUI thread."""
        return Origin.capture(bpy.context) if not self._background and current_thread() is main_thread() else None

    @contextmanager
    def deferred[**P](self, write: Callable[P, Outcome[Option[str]]], /, *, abandon: Callable[P, None] | None = None, origin: Callable[P, Origin | None] | None = None) -> Generator[Callable[P, None]]:
        """Queues scoped writes once per pass in their supplied or current editor. Releases abandoned requests."""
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
                origin=self.origin() if origin is None else origin(*args, **kwargs),
                scope=scope,
                apply=partial(write, *args, **kwargs),
                current=lambda: self._queue is queue,
                close=cleanup.close,
            )
            if isinstance(answer := self._submit(request, queue), Error):
                self._on_fault(answer.error)

        try:
            yield called
        finally:
            scope.clear()


# --- [OPERATIONS] -----------------------------------------------------------------------


def _interface_locked() -> bool:
    manager = bpy.context.window_manager
    return bool(manager and manager.is_interface_locked)


def _discarded(requests: Iterable[WorkStep], /) -> tuple[Fault, ...]:
    return tuple(
        fault
        for work in reversed({id(request): request for request in requests if isinstance(request, _Closable)}.values())
        for fault in bpy_call(type(work).__name__, work.close).swap().default_value(())
    )


def _advanced(request: WorkStep, /) -> Outcome[Option[WorkStep]]:
    match bpy_call(type(request).__name__, request.advanced).bind(identity):
        case Error(faults):
            return Error((*faults, *_discarded((request,))))
        case answer:
            return answer


def _refused(request: WorkStep, cause: BlenderReason, member: str, /) -> Error[Faults]:
    return Error((*Fault.of(cause, type(request).__name__, member=member), *_discarded((request,))))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Origin", "Scheduler", "WorkStep", "host_blocked"]
