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

from rasm.addons.registration.lifetimes import EventListeners, FILE_CHANGED, FILE_CHANGING, timed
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
class CapturedContext:
    """Window, scene, view layer and editor that deferred work returns to."""

    window: int
    screen: int
    scene: int
    view_layer: int
    editor: tuple[int, int] | None
    region: int | None

    @classmethod
    def of(cls, context: bpy.types.Context, /) -> Self | None:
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

    def override(self, /, *, editor: bool = True) -> "bpy.types.ContextTempOverride | None":
        """Reopen the captured context while its scene, editor and region still match, or its window and scene alone without `editor`."""
        context = bpy.context
        manager = context.window_manager
        window = next((held for held in manager.windows if held.as_pointer() == self.window), None) if manager else None
        if window is None or (window.screen.session_uid, window.scene.session_uid, window.view_layer.as_pointer()) != (self.screen, self.scene, self.view_layer):
            return None
        if not editor:
            return context.temp_override(window=window)
        area = next((held for areas in (window.screen.areas, window.global_areas) for held in areas if (held.as_pointer(), (held.spaces.active or held).as_pointer()) == self.editor), None)
        region = next((held for held in area.regions if held.as_pointer() == self.region), None) if area else None
        return context.temp_override(window=window, area=area, region=region) if (area or self.editor is None) and (region or self.region is None) else None


@dataclass(frozen=True, slots=True, kw_only=True)
class _Write:
    arguments: tuple[tuple[object, ...], dict[str, object]]
    captured: CapturedContext | None
    named: bool
    scope: Event
    apply: Callable[[], Outcome[Option[str]]] = field(compare=False)
    current: Callable[[], bool] = field(compare=False)
    close: Callable[[], None] = field(compare=False)

    def advanced(self) -> Outcome[Option[Self]]:
        if not self.scope.is_set():
            self.close()
            return Ok(NOTHING)
        captured = self.captured
        match nullcontext() if captured is None else captured.override() or (None if self.named else captured.override(editor=False) or nullcontext()):
            case None:
                return Error(Fault.of(Reason.ABSENT, "deferred write", member="originating window or editor"))
            case override:
                with override:
                    answer = self.apply()
                    match answer:
                        case Ok(Some(message)) if captured is not None and self.current():
                            return Ok(NOTHING) if bpy.ops.ed.undo_push(message=message) == {"FINISHED"} else Error(Fault.of(BlenderReason.REFUSED, message, member="undo step"))
                        case _:
                            return answer.map(lambda _: NOTHING)


def host_blocked(jobs: "Iterable[rna_enums.WmJobTypeItems]" = ("RENDER", "RENDER_PREVIEW"), /) -> bool:
    """Whether Blender locks its interface or is running any of the given jobs."""
    return _interface_locked() or any(map(bpy.app.is_job_running, jobs))


class Scheduler(AbstractContextManager["Scheduler"]):
    """Owns a main-loop queue in the GUI and bounded synchronous work in background, refused while the operation that reached it locks the interface."""

    __slots__ = ("_background", "_backoff", "_blocked", "_listeners", "_lock", "_max_seconds", "_max_steps", "_min_interval", "_on_fault", "_queue", "_repeating", "_scope")

    def __init__(
        self,
        on_fault: Callable[[Faults], None],
        /,
        *,
        listeners: EventListeners | None = None,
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
        self._listeners, self._scope, self._lock = listeners or EventListeners(), ExitStack(), Lock()
        self._queue: list[WorkStep] | None = [] if self._background else None
        self._repeating: dict[Callable[[], Outcome[float | None]], Callable[[], float | None]] | None = None

    @override
    def __enter__(self) -> Self:
        with ExitStack() as stack:
            self._listeners.attached(stack, lambda *_: self._reset(None), *FILE_CHANGING, bpy.app.handlers.exit_pre)
            self._listeners.attached(stack, lambda *_: self._reset([]), *FILE_CHANGED)
            if not self._background:
                timed(stack, self._tick, self._min_interval)
            stack.callback(self._reset, None)
            stack.callback(self._stopped)
            self._reset([])
            self._repeating = {}
            self._scope.push(stack.pop_all())
        return self

    @override
    def __exit__(self, *_: object) -> None:
        self._scope.close()

    def _reset(self, queue: list[WorkStep] | None, /) -> None:
        with self._lock:
            pending, self._queue = self._queue, queue
        self._discard(pending or ())

    def _stopped(self) -> None:
        timers = bpy.app.timers
        held, self._repeating = self._repeating, None
        for tick in filter(timers.is_registered, (held or {}).values()):
            timers.unregister(tick)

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

    def run(self, request: WorkStep, /, *, later: bool = False) -> Outcome[None]:
        """Advance work now where the main thread is ready, else on the main loop, which `later` always waits for.

        In background, where no main loop runs, the work advances to its end inside the call.

        Returns:
            The fault of a step that ran inside the call, or of a scheduler that takes no work.
        """
        queue = self._queue
        if not later and not self._background and current_thread() is main_thread() and queue is not None and not self._blocked() and self._queue is queue:
            return _advanced(request).bind(lambda continued: continued.map(lambda work: self._submit(work, queue)).default_value(Ok(None)))
        return self._submit(request, queue)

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

    def repeat(self, step: Callable[[], Outcome[float | None]], /, *, after: float = 0.0, persistent: bool = True) -> None:
        """Call a step on the main loop until it returns `None`, waiting the seconds it returns between calls.

        Asking for an equal step while it runs changes nothing, and once it stopped starts it again. A refusal is logged and stops it, as does the add-on's release.
        No call is made while Blender renders or locks its interface, and none in background, where no main loop runs. A step that is not `persistent` ends when another file loads.
        """
        timers, running = bpy.app.timers, self._repeating
        if running is None or self._background or ((held := running.get(step)) is not None and timers.is_registered(held)):
            return
        for ended in tuple(asked for asked, held in running.items() if not timers.is_registered(held)):
            del running[ended]

        def tick() -> float | None:
            return self._backoff if self._blocked() else bpy_call(step, step).bind(identity).map_error(self._on_fault).default_value(None)

        running[step] = tick
        timers.register(tick, first_interval=after, persistent=persistent)

    def captured(self) -> CapturedContext | None:
        """Capture the current editor on Blender's GUI thread."""
        return CapturedContext.of(bpy.context) if not self._background and current_thread() is main_thread() else None

    @contextmanager
    def deferred[**P](
        self, write: Callable[P, Outcome[Option[str]]], /, *, abandon: Callable[P, None] | None = None, captured: Callable[P, CapturedContext | None] | None = None
    ) -> Generator[Callable[P, None]]:
        """Yield a call that queues the write, once per pass for equal arguments, in the editor it is called from or what is open once that has closed.

        `captured` names another editor, without which the write is refused. The text a write returns names its undo step.
        `abandon` receives the arguments of a write that never ran.
        """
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
                captured=self.captured() if captured is None else captured(*args, **kwargs),
                named=captured is not None,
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

__all__ = ["CapturedContext", "Scheduler", "WorkStep"]
