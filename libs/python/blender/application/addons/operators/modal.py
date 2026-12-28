"""Modal operators: the pointer movement and keys of a gesture, live previews, rollback and timers."""

from collections.abc import Callable, Generator, Iterator
from contextlib import contextmanager, ExitStack
from dataclasses import dataclass, field
from enum import Enum
from functools import partial
from typing import Final, TYPE_CHECKING

from bl_ui.space_statusbar import STATUSBAR_HT_header
import bpy
from expression import Error, identity, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.addons.lifecycle.resources import Resource
from rasm.addons.operators.operator import Body, Call, Draw
from rasm.addons.registration.classes import Interface
from rasm.addons.registration.declarations import Declarations
from rasm.addons.registration.lifetimes import FILE_CHANGING, hook_draw
from rasm.datablocks.errors import bpy_call
from rasm.records.faults import accumulated, Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

MODIFIERS = tuple((key, key.lower()) for key in ("SHIFT", "CTRL", "ALT", "OSKEY", "HYPER"))

# --- [TYPES] ----------------------------------------------------------------------------

# --- [GESTURES]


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


# --- [OPERATORS]


class Tick[S, T: bpy.types.PropertyGroup = bpy.types.PropertyGroup](msgspec.Struct, frozen=True, kw_only=True):
    """Step taken every `interval` seconds, with the seconds since the start. Returning Nothing finishes the operator."""

    interval: float
    body: Callable[[Call[T], S, float], Outcome[Option[S]]]
    progress: Callable[[S], float] | None = None


@dataclass(slots=True, kw_only=True)
class _Run[S, T: bpy.types.PropertyGroup]:
    initial: S
    state: S
    manager: bpy.types.WindowManager
    window: bpy.types.Window
    workspace: bpy.types.WorkSpace
    area: bpy.types.Area | None
    region: bpy.types.Region | None
    press: Press
    timer: tuple[Tick[S, T], bpy.types.Timer] | None = None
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

    def restore(self, context: bpy.types.Context, restore: Callable[[S], Outcome[None]], /) -> Outcome[None]:
        match next((window for window in self.manager.windows if window == self.window), None):
            case None:
                return Ok(None)
            case window:
                area = next((area for area in (*window.screen.areas, *window.global_areas) if area == self.area), None)
                region = next((region for region in area.regions if region == self.region), None) if area is not None else None
                with context.temp_override(window=window, area=area, region=region):
                    return restore(self.initial)


class Modal[S, T: bpy.types.PropertyGroup = bpy.types.PropertyGroup](msgspec.Struct, frozen=True, kw_only=True):
    """Gesture that runs an operator when it is confirmed and restores the start when it is cancelled.

    A gesture that grabs the pointer keeps every key to itself, as Blender's own do. The others leave keys they do not use to Blender.
    Undo, redo and another file end it without the restore, as they replace the data it would restore.
    Each function reads the `Call` of the operator, its context the one of the event.
    `begin` returns the state the gesture works on. `preview` shows each movement and returns the status text, `event` handles raw events in its place, and `status` draws in the status bar.
    `release` runs after either ending, and also when the add-on is disabled or the window closes.
    """

    begin: Callable[[Call[T], Travel], Outcome[S]]
    gesture: Gesture = Gesture.TIMED
    cursor: "rna_enums.WindowCursorItems | None" = None
    use_cursor_region: bool = False
    preview: Callable[[Call[T], S, Travel], Outcome[Option[str]]] = lambda _call, _state, _travel: Ok(NOTHING)
    restore: Callable[[Call[T], S], Outcome[None]] = lambda _call, _state: Ok(None)
    tick: Tick[S, T] | None = None
    status: Draw[S] | None = None
    event: Callable[[Call[T], S, bpy.types.Event], Outcome[tuple[S, "rna_enums.OperatorReturnItems"]]] | None = None
    release: Callable[[Call[T], S], Outcome[None]] | None = None
    asks: bool = False

    def classed(self, body: Body[T], base: type[bpy.types.Operator], /) -> Declarations:
        """Derive the operator class with its modal callbacks, ending live gestures before the class goes."""
        runs: dict[bpy.types.Operator, _Run[S, T]] = {}
        cursor = self.cursor or self.gesture.cursor
        tracks = self.gesture is not Gesture.TIMED
        actions = {"CANCEL", "APPLY", "SNAP", "SNAP_OFF"} if tracks else {"CANCEL"}
        motion = {"TIMER", "MOUSEMOVE", "INBETWEEN_MOUSEMOVE"} if tracks else {"TIMER"}
        progress = self.tick.progress if self.tick is not None else None

        def bindings(context: bpy.types.Context) -> Iterator[tuple[str, bpy.types.KeyMapItem]]:
            return ((action, item) for item in active_items(context, "Standard Modal Map") if (action := str(item.propvalue)) in actions)

        def hinted(run: _Run[S, T], header: bpy.types.Header, context: bpy.types.Context) -> None:
            if (layout := header.layout) is not None and run.workspace == context.workspace:
                shortcuts = {action: item for action, item in reversed(tuple(bindings(context))) if action != "SNAP_OFF"} if self.event is None else {}
                precision = next(precision_keys(context), None) if self.gesture.flags else None
                seq.iter(lambda item: layout.template_event_from_keymap_item(item, text=bpy.types.UILayout.enum_item_name(item, "propvalue", item.propvalue)))((
                    *shortcuts.values(),
                    *option.of_optional(precision).to_list(),
                ))
                seq.iter(lambda text: layout.label(text=text))(run.text.to_list())
                if self.status is not None:
                    self.status(layout, context, run.state, body.addon)
                if progress is not None:
                    layout.progress(factor=progress(run.state))

        def ended(operator: bpy.types.Operator, rollback: Option[bpy.types.Context]) -> Outcome[None]:
            match runs.pop(operator, None):
                case None:
                    return Ok(None)
                case run:
                    subject = operator.bl_idname
                    call = body.call(operator, rollback.default_value(bpy.context))
                    return accumulated((
                        *(bpy_call(subject, run.restore, context, partial(self.restore, call)).bind(identity) for context in rollback.to_list()),
                        *(bpy_call(subject, release, call, run.state).bind(identity) for release in option.of_optional(self.release).to_list()),
                        bpy_call(subject, MODAL_STATUS[body.addon].release, operator),
                        *(bpy_call(subject, run.manager.event_timer_remove, timer) for _, timer in option.of_optional(run.timer).to_list()),
                        bpy_call(subject, redraw_status, run.window),
                    )).map(lambda _: None)

        def guarded[**P, R](operator: bpy.types.Operator, context: bpy.types.Context, action: Callable[P, Outcome[R]], /, *args: P.args, **kwargs: P.kwargs) -> Outcome[R]:
            attempted: Outcome[Outcome[R]] = bpy_call(operator.bl_idname, action, *args, **kwargs)
            return attempted.bind(identity).map_error(lambda faults: (faults[0], *faults[1:], *ended(operator, Some(context)).swap().default_value(())))

        def began(operator: bpy.types.Operator, context: bpy.types.Context, event: bpy.types.Event) -> Outcome[set["rna_enums.OperatorReturnItems"]]:
            match context.window_manager, context.window, context.preferences:
                case bpy.types.WindowManager() as manager, bpy.types.Window(workspace=workspace) as window, bpy.types.Preferences(inputs=inputs, system=system):
                    threshold = inputs.drag_threshold_tablet if event.is_tablet else inputs.drag_threshold_mouse if event.type.endswith("MOUSE") else inputs.drag_threshold
                case _:
                    return Error(Fault.of(Reason.ABSENT, context, member="window"))
            press = Press.at(event, threshold=int(threshold * system.ui_scale))
            pressed = pressed_keys(frozenset(), event)
            operator.options.use_cursor_region = self.use_cursor_region

            def attach(state: S) -> Outcome[set["rna_enums.OperatorReturnItems"]]:
                run = runs[operator] = _Run(initial=state, state=state, manager=manager, window=window, workspace=workspace, area=context.area, region=context.region, press=press, pressed=pressed)
                run.timer = (self.tick, manager.event_timer_add(self.tick.interval, window=window)) if self.tick is not None else None
                MODAL_STATUS[body.addon].attach(operator, window, cursor, partial(hinted, run))
                redraw_status(window)
                return Ok({"RUNNING_MODAL"}) if manager.modal_handler_add(operator) else Error(Fault.of(Reason.FAILED, "WindowManager.modal_handler_add"))

            return guarded(operator, context, lambda: self.begin(body.call(operator, context), press.travel(event, snapped=False, precise=precise(context, event, pressed))).bind(attach))

        def standard(run: _Run[S, T], call: Call[T], event: bpy.types.Event) -> Outcome["rna_enums.OperatorReturnItems"]:
            context = call.context
            previous, run.pressed = run.pressed, pressed_keys(run.pressed, event)
            action = next((name for name, item in bindings(context) if matches_event(item, event, previous)), None) if event.type not in motion else None
            match action:
                case "CANCEL":
                    return Ok("CANCELLED")
                case "SNAP":
                    run.snapped = True
                case "SNAP_OFF":
                    run.snapped = any(item.type in run.pressed for name, item in bindings(context) if name == "SNAP")
                case None if event.type not in motion:
                    return Ok("RUNNING_MODAL" if self.gesture.flags else "PASS_THROUGH")
                case _:
                    pass
            travel = run.press.travel(event, snapped=run.snapped, precise=precise(context, event, run.pressed))

            def presented(text: Option[str]) -> "rna_enums.OperatorReturnItems":
                if text != run.text:
                    run.text = text
                    redraw_status(run.window)
                return "FINISHED" if action == "APPLY" else "RUNNING_MODAL"

            return self.preview(call, run.state, travel).map(presented)

        def custom(
            handler: Callable[[Call[T], S, bpy.types.Event], Outcome[tuple[S, "rna_enums.OperatorReturnItems"]]], run: _Run[S, T], call: Call[T], event: bpy.types.Event
        ) -> Outcome["rna_enums.OperatorReturnItems"]:
            def presented(answer: tuple[S, "rna_enums.OperatorReturnItems"]) -> "rna_enums.OperatorReturnItems":
                run.state, outcome = answer
                if self.status is not None:
                    redraw_status(run.window)
                return outcome

            return handler(call, run.state, event).map(presented)

        consume = partial(custom, self.event) if self.event is not None else standard

        def advanced(run: _Run[S, T], call: Call[T], event: bpy.types.Event, state: Option[S]) -> Outcome["rna_enums.OperatorReturnItems"]:
            match state:
                case Some(value):
                    run.state = value
                    redraw_status(run.window)
                    return consume(run, call, event)
                case _:
                    return Ok("FINISHED")

        def handled(run: _Run[S, T], call: Call[T], event: bpy.types.Event) -> Outcome["rna_enums.OperatorReturnItems"]:
            match event.type, run.timer:
                case "TIMER", (tick, timer) if (elapsed := timer.time_duration) != run.elapsed:
                    run.elapsed = elapsed
                    return tick.body(call, run.state, elapsed).bind(partial(advanced, run, call, event))
                case "TIMER", _:
                    return Ok("PASS_THROUGH")
                case _:
                    return consume(run, call, event)

        def cancel(operator: bpy.types.Operator, context: bpy.types.Context) -> None:
            body.reported(operator, ended(operator, Some(context)).map(lambda _: {"CANCELLED"}))

        def stepped(operator: bpy.types.Operator, context: bpy.types.Context, event: bpy.types.Event) -> Outcome[set["rna_enums.OperatorReturnItems"]]:
            run = runs.get(operator)
            result = (
                handled(run, body.call(operator, context), event)
                if run is not None and event.type != "WINDOW_DEACTIVATE" and run.presented(context, cursor_region=self.use_cursor_region)
                else Ok("CANCELLED")
            )

            def finished(outcome: "rna_enums.OperatorReturnItems") -> Outcome[set["rna_enums.OperatorReturnItems"]]:
                if outcome == "FINISHED":
                    return Ok(body.modal_finished(operator, context, partial(ended, operator)))
                if outcome == "CANCELLED":
                    return ended(operator, Some(context)).map(lambda _: {"CANCELLED"})
                return Ok({outcome})

            return result.bind(finished)

        def modal(operator: bpy.types.Operator, context: bpy.types.Context, event: bpy.types.Event) -> set["rna_enums.OperatorReturnItems"]:
            return body.reported(operator, guarded(operator, context, stepped, operator, context, event))

        def stopped(rollback: Option[bpy.types.Context]) -> None:
            seq.iter(lambda operator: body.addon.log.faults(ended(operator, rollback)))(reversed(tuple(runs)))

        @contextmanager
        def scoped() -> Generator[Outcome[None]]:
            with ExitStack() as stack:
                stack.callback(lambda: stopped(Some(bpy.context)))
                body.addon.listeners.attached(stack, lambda *_: stopped(NOTHING), *FILE_CHANGING)
                yield Ok(None)

        namespace = {"bl_options": base.bl_options | self.gesture.flags, "modal": modal, "cancel": cancel, "invoke": body.invoking(began)}
        return body.derived(base, namespace), MODAL_STATUS, Interface(scoped)


@dataclass(slots=True, kw_only=True)
class ModalStatus:
    """Status text and cursor of each running modal operator, the newest one in a window shown."""

    scope: ExitStack
    active: dict[bpy.types.Operator, tuple[bpy.types.Window, "rna_enums.WindowCursorItems | None", Callable[[bpy.types.Header, bpy.types.Context], None]]] = field(default_factory=dict, init=False)

    def draw(self, header: object, context: bpy.types.Context, /) -> None:
        """Draw the most recently attached operator's status for this window."""
        match header, next((draw for window, _, draw in reversed(self.active.values()) if window == context.window), None):
            case bpy.types.Header() as held, draw if draw is not None:
                draw(held, context)
            case _:
                return

    def attach(self, operator: bpy.types.Operator, window: bpy.types.Window, cursor: "rna_enums.WindowCursorItems | None", draw: Callable[[bpy.types.Header, bpy.types.Context], None], /) -> None:
        """Show the operator's status and optional modal cursor."""
        if not self.active:
            self.scope.callback(hook_draw(STATUSBAR_HT_header, self.draw, prepend=True))
        self.active[operator] = window, cursor, draw
        if cursor is not None:
            window.cursor_modal_set(cursor)

    def release(self, operator: bpy.types.Operator, /) -> None:
        """Restore the preceding modal cursor and remove the last status hook when idle."""
        held = self.active.get(operator)
        if held is None:
            return
        window, _, _ = held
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


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [KEYS]


def active_items(context: bpy.types.Context, name: str, /) -> Iterator[bpy.types.KeyMapItem]:
    """Read enabled bindings from the user keymap including overrides."""
    active = option.of_optional(context.window_manager).bind(lambda manager: option.of_optional(manager.keyconfigs.user))
    return (item for user in active.to_list() if (keymap := user.keymaps.get(name)) is not None for item in keymap.active().keymap_items if item.active)


def precision_keys(context: bpy.types.Context, /) -> Iterator[bpy.types.KeyMapItem]:
    """Find bindings for precise transforms in the active modal keymap."""
    return (item for item in active_items(context, "Transform Modal Map") if str(item.propvalue) == "PRECISION")


def precise(context: bpy.types.Context, event: bpy.types.Event, pressed: frozenset["rna_enums.EventTypeItems"], /) -> bool:
    """Check whether a precision binding is held for this event."""
    return any(item.type in pressed or any(item.type.removeprefix("LEFT_").removeprefix("RIGHT_") == key and getattr(event, member) for key, member in MODIFIERS) for item in precision_keys(context))


def pressed_keys(events: frozenset["rna_enums.EventTypeItems"], event: bpy.types.Event, /) -> frozenset["rna_enums.EventTypeItems"]:
    """Track pressed keys across press, drag and release events."""
    match event.value:
        case "PRESS" | "CLICK_DRAG":
            return events | {event.type}
        case "RELEASE":
            return events - {event.type}
        case _:
            return events


def matches_event(item: bpy.types.KeyMapItem, event: bpy.types.Event, pressed: frozenset["rna_enums.EventTypeItems"], /) -> bool:
    """Match the event and held modifiers against a keymap binding."""
    modifier = event.type.removeprefix("LEFT_").removeprefix("RIGHT_")
    return (
        item.type in {"ANY", event.type}
        and item.value in {"ANY", event.value}
        and (item.repeat or not event.is_repeat)
        and (event.value != "CLICK_DRAG" or item.direction in {"ANY", event.direction})
        and (item.key_modifier == "NONE" or item.key_modifier in pressed)
        and (item.any or all(modifier == key or getattr(item, member) in {-1, getattr(event, member)} for key, member in MODIFIERS))
    )


# --- [STATUS]


def redraw_status(window: bpy.types.Window, /) -> None:
    """Request a redraw of each status bar in the window."""
    seq.iter(lambda area: area.tag_redraw())(area for area in window.global_areas if area.type == "STATUSBAR")


@contextmanager
def modal_status(_addon: object, /) -> Generator[ModalStatus]:
    with ExitStack() as stack:
        yield ModalStatus(scope=stack)


# --- [COMPOSITION] ----------------------------------------------------------------------

MODAL_STATUS: Final = Resource(made=modal_status)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Gesture", "Modal", "Tick", "Travel"]
