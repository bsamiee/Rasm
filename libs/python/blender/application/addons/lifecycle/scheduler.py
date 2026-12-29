"""Work on the main loop: steps of a generator, writes deferred to the editor they came from, and steps repeated."""

from collections.abc import Callable, Generator, Hashable, Reversible
from contextlib import AbstractContextManager, contextmanager, ExitStack, nullcontext
from threading import current_thread, Event, Lock, main_thread
from typing import Final, override, Self

import bpy
from expression import Error, identity, Ok, Option
from expression.collections import seq
import msgspec

from rasm.addons.registration.lifetimes import EventListeners, FILE_CHANGED, FILE_CHANGING
from rasm.addons.screens.areas import AreaRef, open_windows, window_screen
from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.records.faults import accumulated, Fault, Faults, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

_INTERVAL: Final = 1 / 60
_PAUSE: Final = 0.05

# --- [TYPES] ----------------------------------------------------------------------------


class CapturedContext(msgspec.Struct, frozen=True):
    """Window, scene, view layer and editor that deferred work returns to."""

    window: tuple[int, int]
    scene: int
    view_layer: int
    editor: AreaRef | None

    @classmethod
    def of(cls, context: bpy.types.Context, /) -> Self | None:
        """Remember the active window, editor and region without retaining native pointers to their data."""
        window = getattr(context, "window", None)
        if not isinstance(window, bpy.types.Window):
            return None
        area = context.area
        return cls(window_screen(window), window.scene.session_uid, window.view_layer.as_pointer(), None if area is None else AreaRef.of(window, area, context.region).to_optional())

    def override(self, /, *, editor: bool = True, fallback: bool = False) -> "bpy.types.ContextTempOverride | None":
        """Reopen the captured window and scene. Restore the editor when requested, keeping just the window if the editor closed and `fallback` allows it."""
        held = (window for window in open_windows() if window_screen(window) == self.window and (window.scene.session_uid, window.view_layer.as_pointer()) == (self.scene, self.view_layer))
        window, ref = next(held, None), self.editor if editor else None
        if window is None:
            return None
        if ref is None:
            return bpy.context.temp_override(window=window)
        place = ref.resolve().filter(lambda at: at.area.spaces.active is not None and at.area.spaces.active.as_pointer() == ref.space_address)
        return place.map(lambda at: at.override).default_with(lambda: bpy.context.temp_override(window=window) if fallback else None)


class _Work(msgspec.Struct, frozen=True, eq=False):
    """What passes of the main loop take on, until `advance` answers that nothing is left or `close` ends it."""

    title: str
    advance: Callable[[], Outcome[bool]]
    close: Callable[[], object]

    def step(self, cancelled: str | None = None, /) -> Outcome[bool]:
        """Release failed and cancelled work and include any failure of the release."""
        answer = bpy_call(self.title, self.advance).bind(identity) if cancelled is None else Error(Fault.of(BlenderReason.CANCELLED, self.title, member=cancelled))
        return answer.map_error(lambda faults: (faults[0], *faults[1:], *bpy_call(self.title, self.close).swap().default_value(())))


type _Queue = dict[Hashable, _Work]


class Scheduler(AbstractContextManager["Scheduler"]):
    """Owns a main-loop queue in the GUI and synchronous work in background, refused while the operation that reached it locks the interface and held back while somebody draws a stroke."""

    __slots__ = ("_background", "_listeners", "_lock", "_on_fault", "_queue", "_scope", "_timers")

    def __init__(self, on_fault: Callable[[Faults], None], listeners: EventListeners, /) -> None:
        """Holds what receives the faults of work that ran later, and the file events that end it."""
        self._on_fault, self._background = on_fault, bpy.app.background
        self._listeners, self._scope, self._lock = listeners, ExitStack(), Lock()
        self._queue: _Queue | None = {} if self._background else None
        self._timers: dict[object, Callable[[], float | None]] | None = None

    @override
    def __enter__(self) -> Self:
        with ExitStack() as stack:
            self._listeners.attached(stack, lambda *_: self._reset(None), *FILE_CHANGING, bpy.app.handlers.exit_pre)
            self._listeners.attached(stack, lambda *_: self._reset({}), *FILE_CHANGED)
            stack.callback(self._reset, None)
            stack.callback(self._stopped)
            self._reset({})
            self._timers = {}
            self._timed(self, self._tick, _INTERVAL)
            self._scope.push(stack.pop_all())
        return self

    @override
    def __exit__(self, *_: object) -> None:
        self._scope.close()

    @property
    def playing(self) -> bool:
        """Whether an animation plays in any window, which work that would hold it up can wait for."""
        return any(window.screen.is_animation_playing for window in open_windows())

    # --- [TIMERS]

    def _timed(self, asked: object, tick: Callable[[], float | None], after: float, /, *, persistent: bool = True) -> None:
        """Registers a timer once for equal requests while it runs, and none in background, where no main loop runs."""
        timers, held = bpy.app.timers, self._timers
        if held is None or self._background or timers.is_registered(held.get(asked, tick)):
            return
        self._timers = {key: timer for key, timer in held.items() if timers.is_registered(timer)} | {asked: tick}
        timers.register(tick, first_interval=after, persistent=persistent)

    def _stopped(self) -> None:
        timers, held, self._timers = bpy.app.timers, self._timers or {}, None
        seq.iter(timers.unregister)(filter(timers.is_registered, held.values()))

    def repeat(self, step: Callable[[], Outcome[float | None]], /, *, after: float = 0.0, persistent: bool = True, rendering: bool = False) -> None:
        """Call a step on the main loop until it returns `None`, waiting the seconds it returns between calls.

        Asking for an equal step while it runs changes nothing, and once it stopped starts it again. A refusal is logged and stops it, as does the add-on's release.
        No call is made while Blender renders, locks its interface or draws a stroke, unless `rendering` asks for it, and none in background, where no main loop runs.
        A step that is not `persistent` ends when another file loads.
        """

        def tick() -> float | None:
            return _PAUSE if not rendering and blocked() else bpy_call(step, step).bind(identity).map_error(self._on_fault).default_value(None)

        self._timed(step, tick, after, persistent=persistent)

    # --- [QUEUE]

    def _reset(self, queue: _Queue | None, /) -> None:
        with self._lock:
            pending, self._queue = self._queue, queue
        self._discard((pending or {}).values())

    def _discard(self, pending: Reversible[_Work], /) -> None:
        closed = accumulated(bpy_call(work.title, work.close) for work in reversed(pending))
        if isinstance(closed, Error):
            self._on_fault(closed.error)

    def _tick(self) -> float:
        queue = self._queue
        if queue is None or not queue or blocked():
            return _PAUSE
        with self._lock:
            works = queue.copy()
            queue.clear()

        def advanced(work: _Work) -> bool:
            if self._queue is queue:
                return work.step().map_error(self._on_fault).default_value(value=False)
            self._discard((work,))
            return False

        going = {key: work for key, work in works.items() if advanced(work)}
        with self._lock:
            if self._queue is queue:
                later = queue.copy()
                queue.clear()
                queue.update(going | later)
                return _INTERVAL
        self._discard(going.values())
        return _INTERVAL

    def _submit(self, key: Hashable, work: _Work, queue: _Queue | None, /) -> Outcome[None]:
        with self._lock:
            active = queue if self._queue is queue else None
            if active is not None and not self._background:
                active.setdefault(key, work)
                return Ok(None)
        if active is None or current_thread() is not main_thread():
            return work.step("inactive or unavailable scheduler").map(lambda _: None)
        going: Outcome[bool] = Ok(True)
        while going.default_value(value=False):
            going = work.step(None if self._queue is active else "file it began in")
        return going.map(lambda _: None)

    def run(self, steps: Generator[float, None, Outcome[object] | None], /) -> Outcome[None]:
        """Take the steps of a generator on the main loop, the first inside the call where Blender takes changes now.

        In background, where no main loop runs, they all run inside the call. Another file, undo and disabling the add-on close the generator, as its owner can. Its faults are logged.

        Returns:
            The fault of a step that ran inside the call, or of a scheduler that takes no work.
        """

        def advance() -> Outcome[bool]:
            try:
                next(steps)
            except StopIteration as ended:
                answer: Outcome[object] | None = ended.value
                return Ok(False) if answer is None else answer.map(lambda _: False)
            return Ok(True)

        work, queue = _Work(getattr(steps, "__qualname__", "Steps"), advance, steps.close), self._queue
        if self._background or current_thread() is not main_thread() or queue is None or blocked():
            return self._submit(id(steps), work, queue)
        return work.step().bind(lambda going: self._submit(id(steps), work, queue) if going else Ok(None))

    def captured(self) -> CapturedContext | None:
        """Capture the current editor on Blender's GUI thread."""
        return CapturedContext.of(bpy.context) if not self._background and current_thread() is main_thread() else None

    @contextmanager
    def deferred[**P](
        self, write: Callable[P, Outcome[Option[str]]], /, *, abandon: Callable[P, None] | None = None, captured: Callable[P, CapturedContext | None] | None = None
    ) -> Generator[Callable[P, None]]:
        """Yield a call that queues the write, once per pass for equal arguments that can be hashed, in the editor it is called from or what is open once that has closed.

        `captured` names another editor, without which the write is refused. The text a write returns names its undo step.
        `abandon` receives the arguments of a write that never ran.
        """
        scope, title = Event(), "deferred write"
        scope.set()

        def called(*args: P.args, **kwargs: P.kwargs) -> None:
            cleanup, queue = ExitStack(), self._queue
            if abandon is not None:
                cleanup.callback(abandon, *args, **kwargs)
            if not scope.is_set():
                cleanup.close()
                return
            at = self.captured() if captured is None else captured(*args, **kwargs)

            def stored(message: str) -> Outcome[bool]:
                kept = at is None or self._queue is not queue or bpy.ops.ed.undo_push(message=message) == {"FINISHED"}
                return Ok(False) if kept else Error(Fault.of(BlenderReason.REFUSED, message, member="undo step"))

            def advance() -> Outcome[bool]:
                if not scope.is_set():
                    cleanup.close()
                    return Ok(False)
                match nullcontext() if at is None else at.override(fallback=captured is None) or (None if captured is not None else nullcontext()):
                    case None:
                        return Error(Fault.of(Reason.ABSENT, title, member="originating window or editor"))
                    case place:
                        with place:
                            return write(*args, **kwargs).bind(lambda message: message.map(stored).default_value(Ok(False)))

            if isinstance(answer := self._submit((scope, args, tuple(kwargs.items()), at), _Work(title, advance, cleanup.close), queue), Error):
                self._on_fault(answer.error)

        try:
            yield called
        finally:
            scope.clear()


# --- [OPERATIONS] -----------------------------------------------------------------------


def blocked() -> bool:
    """Whether Blender renders, locks its interface or draws a stroke, as a brush holds the evaluated object from its first point to its last and a change evaluates it anew."""
    manager = bpy.context.window_manager
    drawing = any("stroke" in operator.properties.bl_rna.properties for window in open_windows() for operator in filter(None, window.modal_operators))
    return drawing or bool(manager and manager.is_interface_locked) or bpy.app.is_job_running("RENDER") or bpy.app.is_job_running("RENDER_PREVIEW")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CapturedContext"]
