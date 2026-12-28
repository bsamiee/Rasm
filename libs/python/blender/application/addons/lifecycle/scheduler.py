"""Work on the main loop: steps of a generator, writes deferred to the editor they came from, and steps repeated."""

from collections.abc import Callable, Generator, Iterable
from contextlib import AbstractContextManager, contextmanager, ExitStack, nullcontext
from dataclasses import dataclass, field
from functools import partial
from itertools import accumulate, count
from threading import current_thread, Event, Lock, main_thread
from typing import ClassVar, Final, override, Self, TYPE_CHECKING

import bpy
from expression import Error, identity, NOTHING, Ok, Option, Some

from rasm.addons.registration.lifetimes import EventListeners, FILE_CHANGED, FILE_CHANGING, timed
from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.records.faults import Fault, Faults, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

_INTERVAL: Final = 1 / 60
_PAUSE: Final = 0.05
_JOBS: "Final[tuple[rna_enums.WmJobTypeItems, ...]]" = ("RENDER", "RENDER_PREVIEW")

# --- [TYPES] ----------------------------------------------------------------------------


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


@dataclass(frozen=True, slots=True, eq=False)
class _Steps:
    steps: Generator[float, None, Outcome[object] | None]

    @property
    def title(self) -> str:
        return getattr(self.steps, "__qualname__", "Steps")

    def advanced(self) -> Outcome[Option[Self]]:
        try:
            next(self.steps)
        except StopIteration as ended:
            answer: Outcome[object] | None = ended.value
            return Ok(NOTHING) if answer is None else answer.map(lambda _: NOTHING)
        return Ok(Some(self))

    def close(self) -> None:
        self.steps.close()


@dataclass(frozen=True, slots=True, kw_only=True)
class _Write:
    title: ClassVar[str] = "deferred write"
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
                return Error(Fault.of(Reason.ABSENT, self.title, member="originating window or editor"))
            case override:
                with override:
                    answer = self.apply()
                    match answer:
                        case Ok(Some(message)) if captured is not None and self.current():
                            return Ok(NOTHING) if bpy.ops.ed.undo_push(message=message) == {"FINISHED"} else Error(Fault.of(BlenderReason.REFUSED, message, member="undo step"))
                        case _:
                            return answer.map(lambda _: NOTHING)


type _Work = _Steps | _Write


class Scheduler(AbstractContextManager["Scheduler"]):
    """Owns a main-loop queue in the GUI and synchronous work in background, refused while the operation that reached it locks the interface."""

    __slots__ = ("_background", "_listeners", "_lock", "_on_fault", "_queue", "_repeating", "_scope")

    def __init__(self, on_fault: Callable[[Faults], None], listeners: EventListeners, /) -> None:
        """Holds what receives the faults of work that ran later, and the file events that end it."""
        self._on_fault, self._background = on_fault, bpy.app.background
        self._listeners, self._scope, self._lock = listeners, ExitStack(), Lock()
        self._queue: list[_Work] | None = [] if self._background else None
        self._repeating: dict[Callable[[], Outcome[float | None]], Callable[[], float | None]] | None = None

    @override
    def __enter__(self) -> Self:
        with ExitStack() as stack:
            self._listeners.attached(stack, lambda *_: self._reset(None), *FILE_CHANGING, bpy.app.handlers.exit_pre)
            self._listeners.attached(stack, lambda *_: self._reset([]), *FILE_CHANGED)
            if not self._background:
                timed(stack, self._tick, _INTERVAL)
            stack.callback(self._reset, None)
            stack.callback(self._stopped)
            self._reset([])
            self._repeating = {}
            self._scope.push(stack.pop_all())
        return self

    @override
    def __exit__(self, *_: object) -> None:
        self._scope.close()

    def _reset(self, queue: list[_Work] | None, /) -> None:
        with self._lock:
            pending, self._queue = self._queue, queue
        self._discard(pending or ())

    def _stopped(self) -> None:
        timers = bpy.app.timers
        held, self._repeating = self._repeating, None
        for tick in filter(timers.is_registered, (held or {}).values()):
            timers.unregister(tick)

    def _discard(self, pending: Iterable[_Work], /) -> None:
        if faults := _discarded(pending):
            self._on_fault((faults[0], *faults[1:]))

    def _tick(self) -> float:
        queue = self._queue
        if queue is None or not queue or _blocked():
            return _PAUSE
        with self._lock:
            if self._queue is not queue:
                return _PAUSE
            requests = tuple(queue)
            queue.clear()

        def advance(request: _Work) -> Option[_Work]:
            if self._queue is not queue:
                self._discard((request,))
                return NOTHING
            return _advanced(request).map_error(self._on_fault).default_value(NOTHING)

        continued = tuple(work for index, request in enumerate(requests) if requests.index(request) == index for work in advance(request).to_list())
        with self._lock:
            if self._queue is queue:
                queue[:0] = continued
                return _INTERVAL
        self._discard(continued)
        return _INTERVAL

    def run(self, steps: Generator[float, None, Outcome[object] | None], /) -> Outcome[None]:
        """Take the steps of a generator on the main loop, the first inside the call where Blender takes changes now.

        In background, where no main loop runs, they all run inside the call. Another file, undo and disabling the add-on close the generator, as its owner can. Its faults are logged.

        Returns:
            The fault of a step that ran inside the call, or of a scheduler that takes no work.
        """
        request, queue = _Steps(steps), self._queue
        if not self._background and current_thread() is main_thread() and queue is not None and not _blocked() and self._queue is queue:
            return _advanced(request).bind(lambda continued: continued.map(lambda work: self._submit(work, queue)).default_value(Ok(None)))
        return self._submit(request, queue)

    def _submit(self, request: _Work, queue: list[_Work] | None, /) -> Outcome[None]:
        with self._lock:
            active = queue if self._queue is queue else None
            if active is not None and not self._background:
                active.append(request)
                return Ok(None)
        return self._drain(request, active) if active is not None and current_thread() is main_thread() else _refused(request, BlenderReason.CANCELLED, "inactive or unavailable scheduler")

    def _drain(self, request: _Work, queue: list[_Work], /) -> Outcome[None]:
        pause = Event().wait

        def advanced(answer: Outcome[Option[_Work]], _: int) -> Outcome[Option[_Work]]:
            match answer:
                case Ok(Some(work)) if self._queue is not queue:
                    return _refused(work, BlenderReason.CANCELLED, "file it began in")
                case Ok(Some(work)) if _interface_locked():
                    return _refused(work, BlenderReason.LOCKED, "unlocked interface")
                case Ok(Some(_)) if _blocked():
                    pause(_PAUSE)
                    return answer
                case Ok(Some(work)):
                    return _advanced(work)
                case _:
                    return answer

        initial: Outcome[Option[_Work]] = Ok(Some(request))
        answers: Iterable[Outcome[Option[_Work]]] = accumulate(count(), advanced, initial=initial)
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
            return _PAUSE if _blocked() else bpy_call(step, step).bind(identity).map_error(self._on_fault).default_value(None)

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


def _blocked() -> bool:
    return _interface_locked() or any(map(bpy.app.is_job_running, _JOBS))


def _discarded(requests: Iterable[_Work], /) -> tuple[Fault, ...]:
    return tuple(fault for work in reversed({id(request): request for request in requests}.values()) for fault in bpy_call(work.title, work.close).swap().default_value(()))


def _advanced(request: _Work, /) -> Outcome[Option[_Work]]:
    match bpy_call(request.title, request.advanced).bind(identity):
        case Error(faults):
            return Error((*faults, *_discarded((request,))))
        case answer:
            return answer


def _refused(request: _Work, cause: BlenderReason, member: str, /) -> Error[Faults]:
    return Error((*Fault.of(cause, request.title, member=member), *_discarded((request,))))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CapturedContext"]
