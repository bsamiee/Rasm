"""Scoped modal gestures, timers and native status feedback."""

from collections.abc import Callable, Generator, Iterator
from contextlib import contextmanager
from dataclasses import dataclass
from enum import Enum
from functools import partial
from itertools import chain
from time import monotonic_ns
from typing import ClassVar, TYPE_CHECKING

from bl_ui.space_statusbar import STATUSBAR_HT_header
import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, Reason

from ..data.lifecycle.acquisitions import hook_draw, Tier
from ..data.lifecycle.registration import Acquisitions
from ..errors import attempt
from .operators import Body

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [MODELS] ---------------------------------------------------------------------------


class Gesture(Enum):
    """Pointer movement with the modal cursor and native grab flags."""

    DRAG = ("SCROLL_XY", "GRAB_CURSOR")
    DRAG_X = ("SCROLL_X", "GRAB_CURSOR_X")
    DRAG_Y = ("SCROLL_Y", "GRAB_CURSOR_Y")
    TRACK = ("CROSSHAIR", None)
    TIMED = (None, None)

    def __init__(self, cursor: "rna_enums.WindowCursorItems | None", grab: "rna_enums.OperatorTypeFlagItems | None") -> None:
        """Keeps the cursor and the native flags needed for a grabbed gesture."""
        self.cursor = cursor
        self.flags: frozenset[rna_enums.OperatorTypeFlagItems] = frozenset() if grab is None else frozenset(("BLOCKING", grab))


class Travel(msgspec.Struct, frozen=True, kw_only=True):
    """Region position, movement from press, and native tablet input."""

    x: int
    y: int
    dx: int
    dy: int
    dragged: bool
    precise: bool
    snapped: bool
    pressure: float
    tilt: tuple[float, float]
    type: "rna_enums.EventTypeItems"
    value: "rna_enums.EventValueItems"


class Press(msgspec.Struct, frozen=True, kw_only=True):
    """Press origin and device threshold in window pixels."""

    x: int
    y: int
    threshold: int

    @classmethod
    def at(cls, event: bpy.types.Event, /, *, threshold: int = 0) -> "Press":
        """Captures the press position before Blender recognized a drag."""
        x, y = (event.mouse_prev_press_x, event.mouse_prev_press_y) if event.value == "CLICK_DRAG" else (event.mouse_x, event.mouse_y)
        return cls(x=x, y=y, threshold=threshold)

    def travel(self, event: bpy.types.Event, *, snapped: bool, precise: bool) -> Travel:
        """Measures the event from the press origin."""
        dx, dy = event.mouse_x - self.x, event.mouse_y - self.y
        return Travel(
            x=event.mouse_region_x,
            y=event.mouse_region_y,
            dx=dx,
            dy=dy,
            dragged=event.value == "CLICK_DRAG" or max(abs(dx), abs(dy)) > self.threshold,
            precise=precise,
            snapped=snapped,
            pressure=event.pressure,
            tilt=(event.tilt[0], event.tilt[1]),
            type=event.type,
            value=event.value,
        )


class Tick[S](msgspec.Struct, frozen=True, kw_only=True):
    """Native timer interval, step, and optional progress. Nothing finishes a run."""

    interval: float
    body: Callable[[bpy.types.Context, S, float], Outcome[Option[S]]]
    progress: Option[Callable[[S], float]] = NOTHING


@dataclass(slots=True, kw_only=True)
class _Run[S]:
    initial: S
    state: S
    manager: bpy.types.WindowManager
    window: bpy.types.Window
    workspace: bpy.types.WorkSpace
    area: bpy.types.Area | None
    region: bpy.types.Region | None
    press: Press
    timer: bpy.types.Timer | None = None
    text: Option[str] = NOTHING
    elapsed: float = 0.0
    snapped: bool = False
    pressed: frozenset["rna_enums.EventTypeItems"] = frozenset()

    def presented(self, context: bpy.types.Context, /, *, cursor_region: bool) -> bool:
        return (
            self.window == context.window
            and self.workspace == context.workspace
            and all(origin is None or origin == live for origin, live in ((self.area, context.area), (None if cursor_region else self.region, context.region)))
        )

    def restore(self, context: bpy.types.Context, restore: Callable[[bpy.types.Context, S], Outcome[None]], /) -> Outcome[None]:
        match next((window for window in self.manager.windows if window == self.window), None):
            case None:
                return Ok(None)
            case window:
                area = next((area for area in (*window.screen.areas, *window.global_areas) if area == self.area), None)
                region = next((region for region in area.regions if region == self.region), None) if area is not None else None
                with context.temp_override(window=window, area=area, region=region):
                    return restore(context, self.initial)


class _ModalOperator(bpy.types.Operator):
    if TYPE_CHECKING:
        feedback: tuple[int, rna_enums.WindowCursorItems | None] | None
    else:
        feedback = None


class Modal[S](msgspec.Struct, frozen=True, kw_only=True):
    """Native modal lifetime with preview, rollback, cursor routing and window feedback."""

    asks: ClassVar[bool] = False
    begin: Callable[[bpy.types.Context, Travel], Outcome[S]]
    gesture: Gesture = Gesture.TIMED
    cursor: Option["rna_enums.WindowCursorItems"] = NOTHING
    use_cursor_region: bool = False
    preview: Callable[[bpy.types.Context, S, Travel], Outcome[Option[str]]] = lambda _context, _state, _travel: Ok(NOTHING)
    restore: Callable[[bpy.types.Context, S], Outcome[None]] = lambda _context, _state: Ok(None)
    tick: Option[Tick[S]] = NOTHING
    status: Option[Callable[[bpy.types.UILayout, S], None]] = NOTHING
    event: Option[Callable[[bpy.types.Context, S, bpy.types.Event], Outcome[tuple[S, "rna_enums.OperatorReturnItems"]]]] = NOTHING
    release: Option[Callable[[S], Outcome[None]]] = NOTHING

    def classed[T: bpy.types.PropertyGroup](self, body: Body[T], base: type[bpy.types.Operator], /) -> Acquisitions:
        """Binds the native callbacks and owns live runs until unregistration."""
        runs: dict[_ModalOperator, _Run[S]] = {}
        cursor = self.cursor.to_optional() or self.gesture.cursor
        actions = {"CANCEL"} if self.gesture is Gesture.TIMED else {"CANCEL", "APPLY", "SNAP", "SNAP_OFF"}

        def bindings(context: bpy.types.Context) -> Iterator[bpy.types.KeyMapItem]:
            return (item for item in _items(context, "Standard Modal Map") if item.propvalue in actions)

        def hinted(header: object, context: bpy.types.Context) -> None:
            newest = max(_owners(context.window), key=lambda owner: owner[0], default=None)
            match header, runs.get(newest[1]) if newest is not None else None:
                case bpy.types.Header(layout=bpy.types.UILayout() as layout), _Run() as run if run.workspace == context.workspace:
                    shortcuts = {str(item.propvalue): item for item in reversed(tuple(bindings(context))) if str(item.propvalue) != "SNAP_OFF"} if self.event.is_none() else {}
                    seq.iter(lambda item: layout.template_event_from_keymap_item(item, text=bpy.types.UILayout.enum_item_name(item, "propvalue", item.propvalue)))((
                        *shortcuts.values(),
                        *option.of_optional(next(_precision_keys(context), None) if self.gesture.flags else None).to_list(),
                    ))
                    seq.iter(lambda text: layout.label(text=text))(run.text.to_list())
                    seq.iter(lambda draw: draw(layout, run.state))(self.status.to_list())
                    seq.iter(lambda progress: layout.progress(factor=progress(run.state)))(self.tick.bind(lambda tick: tick.progress).to_list())

        def ended(operator: _ModalOperator, rollback: Option[bpy.types.Context] = NOTHING) -> Outcome[None]:
            match runs.pop(operator, None):
                case None:
                    return Ok(None)
                case run:
                    callbacks = (*(partial(run.restore, context, self.restore) for context in rollback.to_list()), *(partial(release, run.state) for release in self.release.to_list()))
                    effects = (
                        partial(_released, run.window, operator),
                        *(partial(run.manager.event_timer_remove, timer) for timer in option.of_optional(run.timer).to_list()),
                        partial(_redraw, run.window),
                    )
                    return accumulated(
                        chain((attempt(operator.bl_idname, action).bind(lambda result: result) for action in callbacks), (attempt(operator.bl_idname, action) for action in effects))
                    ).map(lambda _: None)

        def began(operator: _ModalOperator, context: bpy.types.Context, event: bpy.types.Event) -> Outcome[set["rna_enums.OperatorReturnItems"]]:
            match context.window_manager, context.window, context.preferences:
                case bpy.types.WindowManager() as manager, bpy.types.Window(workspace=workspace) as window, bpy.types.Preferences(inputs=inputs, system=system):
                    threshold = inputs.drag_threshold_tablet if event.is_tablet else inputs.drag_threshold_mouse if event.type.endswith("MOUSE") else inputs.drag_threshold
                    press = Press.at(event, threshold=int(threshold * system.ui_scale))
                case _:
                    return Error(Fault.of(Reason.ABSENT, context, member="window"))
            pressed = _pressed(frozenset(), event)
            operator.options.use_cursor_region = self.use_cursor_region

            def attach(state: S) -> Outcome[set["rna_enums.OperatorReturnItems"]]:
                run = runs[operator] = _Run(initial=state, state=state, manager=manager, window=window, workspace=workspace, area=context.area, region=context.region, press=press, pressed=pressed)
                run.timer = self.tick.map(lambda tick: manager.event_timer_add(tick.interval, window=window)).to_optional()
                seq.iter(window.cursor_modal_set)(option.of_optional(cursor).to_list())
                operator.feedback = monotonic_ns(), cursor
                _redraw(window)
                return Ok({"RUNNING_MODAL"}) if manager.modal_handler_add(operator) else Error(Fault.of(Reason.FAILED, "WindowManager.modal_handler_add"))

            return owning(operator, context, lambda: self.begin(context, press.travel(event, snapped=False, precise=_precise(context, event, pressed))).bind(attach))

        def handled(run: _Run[S], context: bpy.types.Context, event: bpy.types.Event) -> Outcome["rna_enums.OperatorReturnItems"]:
            previous = run.pressed
            run.pressed = _pressed(previous, event)

            def previewed(outcome: "rna_enums.OperatorReturnItems") -> Outcome["rna_enums.OperatorReturnItems"]:
                travel = run.press.travel(event, snapped=run.snapped, precise=_precise(context, event, run.pressed))

                def updated(text: Option[str]) -> None:
                    run.text = text
                    _redraw(run.window)

                return self.preview(context, run.state, travel).map(lambda text: updated(text) if text != run.text else None).map(lambda _: outcome)

            def consume() -> Outcome["rna_enums.OperatorReturnItems"]:
                def stored(answer: tuple[S, "rna_enums.OperatorReturnItems"]) -> "rna_enums.OperatorReturnItems":
                    run.state, outcome = answer
                    seq.iter(lambda _: _redraw(run.window))(self.status.to_list())
                    return outcome

                return self.event.map(lambda handler: handler(context, run.state, event).map(stored)).default_with(standard)

            def standard() -> Outcome["rna_enums.OperatorReturnItems"]:
                action = next((str(item.propvalue) for item in bindings(context) if _matches(item, event, previous)), None)
                match action, event.type:
                    case _, "TIMER":
                        return previewed("RUNNING_MODAL")
                    case "CANCEL", _:
                        return Ok("CANCELLED")
                    case _ if self.gesture is Gesture.TIMED:
                        return Ok("PASS_THROUGH")
                    case "APPLY", _:
                        return previewed("FINISHED")
                    case ("SNAP" | "SNAP_OFF") as snap, _:
                        run.snapped = snap == "SNAP" or any(item.type in run.pressed for item in bindings(context) if str(item.propvalue) == "SNAP")
                        return previewed("RUNNING_MODAL")
                    case None, "MOUSEMOVE" | "INBETWEEN_MOUSEMOVE":
                        return previewed("RUNNING_MODAL")
                    case _:
                        return Ok("PASS_THROUGH")

            def advanced(state: Option[S]) -> Outcome["rna_enums.OperatorReturnItems"]:
                match state:
                    case Some(value):
                        run.state = value
                        _redraw(run.window)
                        return consume()
                    case _:
                        return Ok("FINISHED")

            match event.type, self.tick, run.timer:
                case "TIMER", Some(tick), bpy.types.Timer() as timer if (elapsed := timer.time_duration) != run.elapsed:
                    run.elapsed = elapsed
                    return tick.body(context, run.state, elapsed).bind(advanced)
                case "TIMER", _, _:
                    return Ok("PASS_THROUGH")
                case _:
                    return consume()

        def cancel(operator: _ModalOperator, context: bpy.types.Context) -> None:
            body.reported(operator, ended(operator, Some(context)).map(lambda _: {"CANCELLED"}))

        def owning[R](operator: _ModalOperator, context: bpy.types.Context, action: Callable[[], Outcome[R]], /) -> Outcome[R]:
            return attempt(operator.bl_idname, action).bind(lambda result: result).map_error(lambda faults: (faults[0], *faults[1:], *ended(operator, Some(context)).swap().default_value(())))

        def modal(operator: _ModalOperator, context: bpy.types.Context, event: bpy.types.Event) -> set["rna_enums.OperatorReturnItems"]:
            def finished(outcome: "rna_enums.OperatorReturnItems") -> Outcome[set["rna_enums.OperatorReturnItems"]]:
                match outcome:
                    case "FINISHED":
                        return Ok(body.modal_finished(operator, context, lambda rollback: ended(operator, rollback)))
                    case "CANCELLED":
                        return ended(operator, Some(context)).map(lambda _: {outcome})
                    case _:
                        return Ok({outcome})

            def stepped() -> Outcome[set["rna_enums.OperatorReturnItems"]]:
                match runs.get(operator):
                    case _Run() as run if event.type != "WINDOW_DEACTIVATE" and run.presented(context, cursor_region=self.use_cursor_region):
                        return handled(run, context, event).bind(finished)
                    case _:
                        return finished("CANCELLED")

            return body.reported(operator, owning(operator, context, stepped))

        @contextmanager
        def scoped() -> Generator[Outcome[None]]:
            remove = hook_draw(STATUSBAR_HT_header, hinted, prepend=True)
            try:
                yield Ok(None)
            finally:
                try:
                    seq.iter(lambda operator: body.identity.telemetry.faulted(ended(operator, Some(bpy.context))))(reversed(tuple(runs)))
                finally:
                    remove()

        namespace = {"bl_options": base.bl_options | self.gesture.flags, "modal": modal, "cancel": cancel, "invoke": body.invoking(began)}
        return body.derived(base, namespace, _ModalOperator), (Tier.OPERATORS, scoped())


# --- [OPERATIONS] -----------------------------------------------------------------------

_modifiers = (("SHIFT", "shift"), ("CTRL", "ctrl"), ("ALT", "alt"), ("OSKEY", "oskey"), ("HYPER", "hyper"))


def _items(context: bpy.types.Context, name: str, /) -> Iterator[bpy.types.KeyMapItem]:
    active = option.of_optional(context.window_manager).bind(lambda manager: option.of_optional(manager.keyconfigs.user))
    return (item for user in active.to_list() if (keymap := user.keymaps.get(name)) is not None for item in keymap.active().keymap_items if item.active)


def _precision_keys(context: bpy.types.Context, /) -> Iterator[bpy.types.KeyMapItem]:
    return (item for item in _items(context, "Transform Modal Map") if str(item.propvalue) == "PRECISION")


def _precise(context: bpy.types.Context, event: bpy.types.Event, pressed: frozenset["rna_enums.EventTypeItems"], /) -> bool:
    return any(item.type in pressed or any(item.type.removeprefix("LEFT_").removeprefix("RIGHT_") == key and getattr(event, member) for key, member in _modifiers) for item in _precision_keys(context))


def _pressed(events: frozenset["rna_enums.EventTypeItems"], event: bpy.types.Event, /) -> frozenset["rna_enums.EventTypeItems"]:
    match event.value:
        case "PRESS" | "CLICK_DRAG":
            return events | {event.type}
        case "RELEASE":
            return events - {event.type}
        case _:
            return events


def _matches(item: bpy.types.KeyMapItem, event: bpy.types.Event, pressed: frozenset["rna_enums.EventTypeItems"], /) -> bool:
    modifier = event.type.removeprefix("LEFT_").removeprefix("RIGHT_")
    return (
        item.type in {"ANY", event.type}
        and item.value in {"ANY", event.value}
        and (item.repeat or not event.is_repeat)
        and (event.value != "CLICK_DRAG" or item.direction in {"ANY", event.direction})
        and (item.key_modifier == "NONE" or item.key_modifier in pressed)
        and (item.any or all(modifier == key or getattr(item, member) in {-1, getattr(event, member)} for key, member in _modifiers))
    )


def _redraw(window: bpy.types.Window, /) -> None:
    seq.iter(lambda area: area.tag_redraw())(area for area in window.global_areas if area.type == "STATUSBAR")


def _owners(window: bpy.types.Window | None, /) -> Iterator[tuple[int, _ModalOperator, "rna_enums.WindowCursorItems | None"]]:
    return (
        (feedback[0], operator, feedback[1])
        for live in option.of_optional(window).to_list()
        for operator in live.modal_operators
        if isinstance(operator, _ModalOperator) and (feedback := operator.feedback) is not None
    )


def _released(window: bpy.types.Window, operator: _ModalOperator, /) -> None:
    match operator.feedback:
        case (started, cursor) if cursor is not None:
            operator.feedback = None
            match max(((time, shown) for time, _, shown in _owners(window) if shown is not None), default=None):
                case None:
                    window.cursor_modal_restore()
                case (earlier, shown) if earlier < started:
                    window.cursor_modal_set(shown)
        case _:
            operator.feedback = None
