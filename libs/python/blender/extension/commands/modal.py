"""Scoped modal gestures, timers and native status feedback."""

from collections.abc import Callable, Generator, Iterator
from contextlib import contextmanager, ExitStack
from dataclasses import dataclass, field
from enum import Enum
from functools import partial
from typing import ClassVar, Final, TYPE_CHECKING

from bl_ui.space_statusbar import STATUSBAR_HT_header
import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, Reason

from ..data.lifecycle.acquisitions import hook_draw, Tier
from ..data.lifecycle.registration import Acquisitions, Resource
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
    timer: tuple[Tick[S], bpy.types.Timer] | None = None
    text: Option[str] = NOTHING
    elapsed: float = 0.0
    snapped: bool = False
    pressed: frozenset["rna_enums.EventTypeItems"] = frozenset()

    def presented(self, context: bpy.types.Context, /, *, cursor_region: bool) -> bool:
        return (
            self.window == context.window
            and self.workspace == context.workspace
            and (self.area is None or self.area == context.area)
            and (cursor_region or self.region is None or self.region == context.region)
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
        runs: dict[bpy.types.Operator, _Run[S]] = {}
        cursor = self.cursor.to_optional() or self.gesture.cursor
        tracks = self.gesture is not Gesture.TIMED
        actions = {"CANCEL", "APPLY", "SNAP", "SNAP_OFF"} if tracks else {"CANCEL"}
        motion = {"TIMER", "MOUSEMOVE", "INBETWEEN_MOUSEMOVE"} if tracks else {"TIMER"}
        progress = self.tick.bind(lambda tick: tick.progress)

        def bindings(context: bpy.types.Context) -> Iterator[tuple[str, bpy.types.KeyMapItem]]:
            return ((action, item) for item in _items(context, "Standard Modal Map") if (action := str(item.propvalue)) in actions)

        def hinted(run: _Run[S], header: bpy.types.Header, context: bpy.types.Context) -> None:
            match header.layout:
                case bpy.types.UILayout() as layout if run.workspace == context.workspace:
                    shortcuts = {action: item for action, item in reversed(tuple(bindings(context))) if action != "SNAP_OFF"} if self.event.is_none() else {}
                    precision = next(_precision_keys(context), None) if self.gesture.flags else None
                    seq.iter(lambda item: layout.template_event_from_keymap_item(item, text=bpy.types.UILayout.enum_item_name(item, "propvalue", item.propvalue)))((
                        *shortcuts.values(),
                        *option.of_optional(precision).to_list(),
                    ))
                    seq.iter(lambda text: layout.label(text=text))(run.text.to_list())
                    seq.iter(lambda draw: draw(layout, run.state))(self.status.to_list())
                    seq.iter(lambda factor: layout.progress(factor=factor(run.state)))(progress.to_list())

        def ended(operator: bpy.types.Operator, rollback: Option[bpy.types.Context]) -> Outcome[None]:
            match runs.pop(operator, None):
                case None:
                    return Ok(None)
                case run:
                    subject = operator.bl_idname
                    return accumulated((
                        *(attempt(subject, run.restore, context, self.restore).bind(lambda result: result) for context in rollback.to_list()),
                        *(attempt(subject, release, run.state).bind(lambda result: result) for release in self.release.to_list()),
                        attempt(subject, _FEEDBACK[body.identity].release, operator),
                        *(attempt(subject, run.manager.event_timer_remove, timer) for _, timer in option.of_optional(run.timer).to_list()),
                        attempt(subject, _redraw, run.window),
                    )).map(lambda _: None)

        def guarded[**P, R](operator: bpy.types.Operator, context: bpy.types.Context, action: Callable[P, Outcome[R]], /, *args: P.args, **kwargs: P.kwargs) -> Outcome[R]:
            attempted: Outcome[Outcome[R]] = attempt(operator.bl_idname, action, *args, **kwargs)
            return attempted.bind(lambda result: result).map_error(lambda faults: (faults[0], *faults[1:], *ended(operator, Some(context)).swap().default_value(())))

        def began(operator: bpy.types.Operator, context: bpy.types.Context, event: bpy.types.Event) -> Outcome[set["rna_enums.OperatorReturnItems"]]:
            match context.window_manager, context.window, context.preferences:
                case bpy.types.WindowManager() as manager, bpy.types.Window(workspace=workspace) as window, bpy.types.Preferences(inputs=inputs, system=system):
                    threshold = inputs.drag_threshold_tablet if event.is_tablet else inputs.drag_threshold_mouse if event.type.endswith("MOUSE") else inputs.drag_threshold
                case _:
                    return Error(Fault.of(Reason.ABSENT, context, member="window"))
            press = Press.at(event, threshold=int(threshold * system.ui_scale))
            pressed = _pressed(frozenset(), event)
            operator.options.use_cursor_region = self.use_cursor_region

            def attach(state: S) -> Outcome[set["rna_enums.OperatorReturnItems"]]:
                run = runs[operator] = _Run(initial=state, state=state, manager=manager, window=window, workspace=workspace, area=context.area, region=context.region, press=press, pressed=pressed)
                run.timer = self.tick.map(lambda tick: (tick, manager.event_timer_add(tick.interval, window=window))).to_optional()
                _FEEDBACK[body.identity].attach(operator, window, cursor, partial(hinted, run))
                _redraw(window)
                return Ok({"RUNNING_MODAL"}) if manager.modal_handler_add(operator) else Error(Fault.of(Reason.FAILED, "WindowManager.modal_handler_add"))

            return guarded(operator, context, lambda: self.begin(context, press.travel(event, snapped=False, precise=_precise(context, event, pressed))).bind(attach))

        def standard(run: _Run[S], context: bpy.types.Context, event: bpy.types.Event) -> Outcome["rna_enums.OperatorReturnItems"]:
            previous, run.pressed = run.pressed, _pressed(run.pressed, event)
            keys = tuple(bindings(context)) if event.type != "TIMER" else ()
            action = next((name for name, item in keys if _matches(item, event, previous)), None)
            outcome: rna_enums.OperatorReturnItems = "RUNNING_MODAL"
            match action:
                case "CANCEL":
                    return Ok("CANCELLED")
                case "APPLY":
                    outcome = "FINISHED"
                case "SNAP" | "SNAP_OFF":
                    run.snapped = action == "SNAP" or any(item.type in run.pressed for name, item in keys if name == "SNAP")
                case _:
                    if event.type not in motion:
                        return Ok("PASS_THROUGH")
            travel = run.press.travel(event, snapped=run.snapped, precise=_precise(context, event, run.pressed))
            match self.preview(context, run.state, travel):
                case Error(faults):
                    return Error(faults)
                case Ok(text):
                    if text != run.text:
                        run.text = text
                        _redraw(run.window)
                    return Ok(outcome)

        def custom(
            handler: Callable[[bpy.types.Context, S, bpy.types.Event], Outcome[tuple[S, "rna_enums.OperatorReturnItems"]]], run: _Run[S], context: bpy.types.Context, event: bpy.types.Event
        ) -> Outcome["rna_enums.OperatorReturnItems"]:
            match handler(context, run.state, event):
                case Error(faults):
                    return Error(faults)
                case Ok((state, outcome)):
                    run.state = state
                    if self.status.is_some():
                        _redraw(run.window)
                    return Ok(outcome)

        consume = self.event.map(lambda handler: partial(custom, handler)).default_value(standard)

        def advanced(run: _Run[S], context: bpy.types.Context, event: bpy.types.Event, state: Option[S]) -> Outcome["rna_enums.OperatorReturnItems"]:
            match state:
                case Some(value):
                    run.state = value
                    _redraw(run.window)
                    return consume(run, context, event)
                case _:
                    return Ok("FINISHED")

        def handled(run: _Run[S], context: bpy.types.Context, event: bpy.types.Event) -> Outcome["rna_enums.OperatorReturnItems"]:
            match event.type, run.timer:
                case "TIMER", (tick, timer) if (elapsed := timer.time_duration) != run.elapsed:
                    run.elapsed = elapsed
                    return tick.body(context, run.state, elapsed).bind(partial(advanced, run, context, event))
                case "TIMER", _:
                    return Ok("PASS_THROUGH")
                case _:
                    return consume(run, context, event)

        def cancel(operator: bpy.types.Operator, context: bpy.types.Context) -> None:
            body.reported(operator, ended(operator, Some(context)).map(lambda _: {"CANCELLED"}))

        def stepped(operator: bpy.types.Operator, context: bpy.types.Context, event: bpy.types.Event) -> Outcome[set["rna_enums.OperatorReturnItems"]]:
            run = runs.get(operator)
            result = handled(run, context, event) if run is not None and event.type != "WINDOW_DEACTIVATE" and run.presented(context, cursor_region=self.use_cursor_region) else Ok("CANCELLED")
            match result:
                case Error(faults):
                    return Error(faults)
                case Ok("FINISHED"):
                    return Ok(body.modal_finished(operator, context, partial(ended, operator)))
                case Ok("CANCELLED"):
                    return ended(operator, Some(context)).map(lambda _: {"CANCELLED"})
                case Ok(outcome):
                    return Ok({outcome})

        def modal(operator: bpy.types.Operator, context: bpy.types.Context, event: bpy.types.Event) -> set["rna_enums.OperatorReturnItems"]:
            return body.reported(operator, guarded(operator, context, stepped, operator, context, event))

        @contextmanager
        def scoped() -> Generator[Outcome[None]]:
            try:
                yield Ok(None)
            finally:
                seq.iter(lambda operator: body.identity.telemetry.faulted(ended(operator, Some(bpy.context))))(reversed(tuple(runs)))

        namespace = {"bl_options": base.bl_options | self.gesture.flags, "modal": modal, "cancel": cancel, "invoke": body.invoking(began)}
        return body.derived(base, namespace), _FEEDBACK, (Tier.OPERATORS, scoped())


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


# --- [PRESENTATION] ---------------------------------------------------------------------


@dataclass(slots=True, kw_only=True)
class _Feedback:
    """Window presentation shared by the active operators of one registration."""

    scope: ExitStack
    active: dict[bpy.types.Operator, tuple[bpy.types.Window, "rna_enums.WindowCursorItems | None", Callable[[bpy.types.Header, bpy.types.Context], None]]] = field(default_factory=dict, init=False)

    def draw(self, header: object, context: bpy.types.Context, /) -> None:
        match header, next((draw for window, _, draw in reversed(self.active.values()) if window == context.window), None):
            case bpy.types.Header() as held, draw if draw is not None:
                draw(held, context)
            case _:
                return

    def attach(self, operator: bpy.types.Operator, window: bpy.types.Window, cursor: "rna_enums.WindowCursorItems | None", draw: Callable[[bpy.types.Header, bpy.types.Context], None], /) -> None:
        if not self.active:
            self.scope.callback(hook_draw(STATUSBAR_HT_header, self.draw, prepend=True))
        self.active[operator] = window, cursor, draw
        if cursor is not None:
            window.cursor_modal_set(cursor)

    def release(self, operator: bpy.types.Operator, /) -> None:
        match self.active.get(operator):
            case None:
                return
            case window, _, _:
                cursors = ((active, cursor) for active, (owner, cursor, _) in reversed(self.active.items()) if owner == window and cursor is not None)
                newest = next(cursors, None)
                owns_cursor = newest is not None and newest[0] == operator
                previous = next(cursors, None) if owns_cursor else None
                del self.active[operator]
        try:
            if owns_cursor:
                match previous:
                    case None:
                        window.cursor_modal_restore()
                    case _, cursor:
                        window.cursor_modal_set(cursor)
        finally:
            if not self.active:
                self.scope.close()


@contextmanager
def _feedback(_identity: object, /) -> Generator[_Feedback]:
    with ExitStack() as stack:
        yield _Feedback(scope=stack)


_FEEDBACK: Final = Resource(made=_feedback)
