"""Native modal gestures with scoped feedback, timers and rollback."""

from collections.abc import Callable, Generator, Iterator
from contextlib import contextmanager, ExitStack
from enum import Enum
from functools import partial
from time import monotonic_ns
from typing import ClassVar, Final, TYPE_CHECKING

from bl_ui.space_statusbar import STATUSBAR_HT_header
import bpy
from expression import Error, NOTHING, Nothing, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, Reason

from ..data.lifecycle.acquisitions import hook_draw, Tier
from ..data.lifecycle.registration import Acquisitions
from ..errors import HostReason, rendered
from .operators import Body

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------


class Gesture(Enum):
    """Pointer movement with the modal cursor it shows and the cursor grab flag it declares."""

    DRAG = ("SCROLL_XY", "GRAB_CURSOR")
    DRAG_X = ("SCROLL_X", "GRAB_CURSOR_X")
    DRAG_Y = ("SCROLL_Y", "GRAB_CURSOR_Y")
    TRACK = ("CROSSHAIR", None)
    TIMED = (None, None)

    def __init__(self, cursor: "rna_enums.WindowCursorItems | None", grab: "rna_enums.OperatorTypeFlagItems | None") -> None:
        """Holds the modal cursor and the grab flag."""
        self.cursor: Option[rna_enums.WindowCursorItems] = option.of_optional(cursor)
        self.grab: Option[rna_enums.OperatorTypeFlagItems] = option.of_optional(grab)


# --- [CONSTANTS] ------------------------------------------------------------------------

STANDARD: Final = "Standard Modal Map"
MODIFIERS: Final[tuple[tuple[tuple[str, ...], Callable[[bpy.types.Event | bpy.types.KeyMapItem], int]], ...]] = (
    (("LEFT_SHIFT", "RIGHT_SHIFT"), lambda held: held.shift),
    (("LEFT_CTRL", "RIGHT_CTRL"), lambda held: held.ctrl),
    (("LEFT_ALT", "RIGHT_ALT"), lambda held: held.alt),
    (("OSKEY",), lambda held: held.oskey),
    (("HYPER",), lambda held: held.hyper),
)
BUTTONS: Final = frozenset({"LEFTMOUSE", "MIDDLEMOUSE", "RIGHTMOUSE", "BUTTON4MOUSE", "BUTTON5MOUSE", "BUTTON6MOUSE", "BUTTON7MOUSE"})

# --- [MODELS] ---------------------------------------------------------------------------


class Travel(msgspec.Struct, frozen=True, kw_only=True):
    """Pointer travel since press with tablet pressure and tilt, precise while a user precision key is held."""

    x: int
    y: int
    dx: int
    dy: int
    dragged: bool
    precise: bool
    snapped: bool
    pressure: float
    tilt: tuple[float, float]


class Press(msgspec.Struct, frozen=True, kw_only=True):
    """Press position and device drag threshold in window pixels."""

    x: int
    y: int
    threshold: int

    @classmethod
    def at(cls, event: bpy.types.Event, /, *, threshold: int = 0) -> "Press":
        """Captures the press origin, including an invoke that starts after Blender recognizes a drag."""
        x, y = (event.mouse_prev_press_x, event.mouse_prev_press_y) if event.value == "CLICK_DRAG" else (event.mouse_x, event.mouse_y)
        return cls(x=x, y=y, threshold=threshold)

    def travel(self, event: bpy.types.Event, *, snapped: bool, precise: bool) -> Travel:
        """Returns travel from press to event."""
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
        )


class Tick[S](msgspec.Struct, frozen=True, kw_only=True):
    """Modal timer interval and state step, Nothing finishing, with optional progress fraction."""

    interval: float
    body: Callable[[bpy.types.Context, S, float], Outcome[Option[S]]]
    progress: Option[Callable[[S], float]] = NOTHING


class Capturing(bpy.types.Operator):
    """Native operator instance with an acquired cursor and its acquisition time."""

    if TYPE_CHECKING:
        modal_cursor: tuple[int, rna_enums.WindowCursorItems] | None
    else:
        modal_cursor = None


class ModalRun[S](msgspec.Struct, frozen=True, kw_only=True):
    """Live modal run with rollback snapshot, held resources, and active pressed event types."""

    initial: S
    state: S
    manager: bpy.types.WindowManager
    window: bpy.types.Window
    workspace: bpy.types.WorkSpace
    area: bpy.types.Area | None
    region: bpy.types.Region | None
    press: Press
    ticking: Option[tuple[Tick[S], bpy.types.Timer]] = NOTHING
    text: Option[str] = NOTHING
    elapsed: float = 0.0
    snapped: bool = False
    pressed: frozenset["rna_enums.EventTypeItems"] = frozenset()

    def presented(self, context: bpy.types.Context, /, *, cursor_region: bool) -> bool:
        """Whether an event reached the run's window and area and its region when fixed."""
        scope = ((self.window, context.window), (self.workspace, context.workspace), (self.area, context.area), (None if cursor_region else self.region, context.region))
        return all(origin is None or origin == current for origin, current in scope)

    def matches(self, item: bpy.types.KeyMapItem, event: bpy.types.Event, /) -> bool:
        """Matches the exposed event fields for a supported gesture action."""
        return (
            item.type in {"ANY", event.type}
            and item.value in {"ANY", event.value}
            and (item.repeat or not event.is_repeat)
            and (item.value != "CLICK_DRAG" or item.direction in {"ANY", event.direction})
            and (item.key_modifier == "NONE" or item.key_modifier in self.pressed)
            and (item.any or all(event.type in keys or read(item) in {-1, read(event)} for keys, read in MODIFIERS))
        )

    def pressed_at(self, event: bpy.types.Event, /) -> "ModalRun[S]":
        """Applies a key press or release to the run's held events."""
        match event.value:
            case "PRESS" if event.type not in self.pressed:
                return msgspec.structs.replace(self, pressed=self.pressed | {event.type})
            case "RELEASE" if event.type in self.pressed:
                return msgspec.structs.replace(self, pressed=self.pressed - {event.type})
            case _:
                return self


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
        """Derives native callbacks and disposes live runs before class unregistration."""
        runs: dict[Capturing, ModalRun[S]] = {}
        active_cursor = self.cursor.or_else(self.gesture.cursor)

        def modifiers(context: bpy.types.Context) -> Iterator[bpy.types.KeyMapItem]:
            return (item for keymap in modal_map(context, "Transform Modal Map").to_list() for item in active(keymap) if str(item.propvalue) == "PRECISION")

        def precision(context: bpy.types.Context, event: bpy.types.Event, pressed: frozenset["rna_enums.EventTypeItems"], /) -> bool:
            return any(item.type in pressed or any(item.type in keys and read(event) for keys, read in MODIFIERS) for item in modifiers(context))

        actions = {"CANCEL"} if self.gesture is Gesture.TIMED else {"CANCEL", "APPLY", "SNAP", "SNAP_OFF"}

        def hinted(header: object, context: bpy.types.Context) -> None:
            match header, next((run for run in reversed(runs.values()) if run.window == context.window and run.workspace == context.workspace), None):
                case bpy.types.Header(layout=bpy.types.UILayout() as layout), ModalRun() as run:
                    items = (
                        *(
                            item
                            for keymap in modal_map(context, STANDARD).to_list()
                            for action, item in {item.propvalue: item for item in reversed(tuple(active(keymap)))}.items()
                            if action in actions - {"SNAP_OFF"} and self.event.is_none()
                        ),
                        *self.gesture.grab.bind(lambda _: option.of_optional(next(modifiers(context), None))).to_list(),
                    )
                    seq.iter(lambda item: layout.template_event_from_keymap_item(item, text=bpy.types.UILayout.enum_item_name(item, "propvalue", item.propvalue)))(items)
                    seq.iter(lambda text: layout.label(text=text))(run.text.to_list())
                    seq.iter(lambda draw: draw(layout, run.state))(self.status.to_list())
                    seq.iter(lambda progress: layout.progress(factor=progress(run.state)))(self.tick.bind(lambda tick: tick.progress).to_list())
                case _:
                    pass

        def began(operator: Capturing, context: bpy.types.Context, event: bpy.types.Event) -> Outcome[set["rna_enums.OperatorReturnItems"]]:
            """Records each owned resource before attaching the native modal handler."""
            match context:
                case bpy.types.Context(
                    window_manager=bpy.types.WindowManager() as manager, window=bpy.types.Window(workspace=workspace) as window, preferences=bpy.types.Preferences(inputs=inputs, system=system)
                ):
                    threshold = inputs.drag_threshold if event.type not in BUTTONS else inputs.drag_threshold_tablet if event.is_tablet else inputs.drag_threshold_mouse
                    press = Press.at(event, threshold=int(threshold * system.ui_scale))
                case _:
                    return Error(Fault.of(Reason.ABSENT, context, member="window"))
            match self.use_cursor_region:
                case True:
                    operator.options.use_cursor_region = True
                case False:
                    pass
            match self.begin(context, press.travel(event, snapped=False, precise=precision(context, event, frozenset()))):
                case Error() as refused:
                    return refused
                case Ok(state):
                    runs[operator] = ModalRun(initial=state, state=state, manager=manager, window=window, workspace=workspace, area=context.area, region=context.region, press=press)

                    def attach() -> bool:
                        runs[operator] = msgspec.structs.replace(runs[operator], ticking=self.tick.map(lambda tick: (tick, manager.event_timer_add(tick.interval, window=window))))
                        seq.iter(lambda cursor: set_cursor(window, operator, cursor))(active_cursor.to_list())
                        redraw_status(window)
                        return manager.modal_handler_add(operator)

                    match attempted(operator, attach):
                        case Ok(True):
                            return Ok({"RUNNING_MODAL"})
                        case Ok():
                            faults = Fault.of(Reason.FAILED, "WindowManager.modal_handler_add")
                        case Error(faults):
                            pass
                    return Error((faults[0], *faults[1:], *ended(operator, Some(context)).swap().default_value(())))

        def ended(operator: Capturing, rollback: Option[bpy.types.Context] = NOTHING) -> Outcome[None]:
            """Disposes the run once and restores its preview in the originating editor."""

            def restored(run: ModalRun[S], context: bpy.types.Context) -> Outcome[None]:
                match next((window for window in run.manager.windows if window == run.window), None):
                    case None:
                        return Ok(None)
                    case window:
                        area = next((area for area in (*window.screen.areas, *window.global_areas) if area == run.area), None)
                        region = next((region for region in area.regions if region == run.region), None) if area is not None else None
                        with context.temp_override(window=window, area=area, region=region):
                            return self.restore(context, run.initial)

            match runs.pop(operator, None):
                case None:
                    return Ok(None)
                case run:
                    return accumulated((
                        *(attempted(operator, partial(restored, run, context)).bind(lambda result: result) for context in rollback.to_list()),
                        *(attempted(operator, partial(release, run.state)).bind(lambda result: result) for release in self.release.to_list()),
                        attempted(operator, partial(restore_cursor, run.window, operator)),
                        *(attempted(operator, partial(run.manager.event_timer_remove, timer)) for _, timer in run.ticking.to_list()),
                        attempted(operator, partial(redraw_status, run.window)),
                    )).map(lambda _: None)

        def handled(operator: Capturing, context: bpy.types.Context, event: bpy.types.Event) -> Outcome["rna_enums.OperatorReturnItems"]:
            """Resolves modal actions from the active map without polling for an operator id on action-only items."""
            match runs.get(operator):
                case ModalRun() as prior if prior.presented(context, cursor_region=self.use_cursor_region):
                    run = runs[operator] = prior.pressed_at(event)
                case _:
                    return Ok("CANCELLED")

            def previewed(current: ModalRun[S], outcome: "rna_enums.OperatorReturnItems") -> Outcome["rna_enums.OperatorReturnItems"]:
                runs[operator] = current
                travel = current.press.travel(event, snapped=current.snapped, precise=precision(context, event, current.pressed))

                def updated(text: Option[str]) -> "rna_enums.OperatorReturnItems":
                    runs[operator] = msgspec.structs.replace(current, text=text)
                    if text != current.text:
                        redraw_status(current.window)
                    return outcome

                return self.preview(context, current.state, travel).map(updated)

            def stored(answer: tuple[S, "rna_enums.OperatorReturnItems"]) -> "rna_enums.OperatorReturnItems":
                state, outcome = answer
                runs[operator] = msgspec.structs.replace(runs[operator], state=state)
                if self.status.is_some():
                    redraw_status(run.window)
                return outcome

            match event.type, run.ticking:
                case "WINDOW_DEACTIVATE", _:
                    return Ok("CANCELLED")
                case "TIMER", Some((tick, timer)) if (elapsed := timer.time_duration) != run.elapsed:
                    match tick.body(context, run.state, elapsed):
                        case Ok(Some(state)):
                            current = runs[operator] = msgspec.structs.replace(run, state=state, elapsed=elapsed)
                            redraw_status(run.window)
                            return self.event.map(lambda handle: handle(context, state, event).map(stored)).default_with(lambda: previewed(current, "RUNNING_MODAL"))
                        case Ok():
                            return Ok("FINISHED")
                        case Error(faults):
                            return Error(faults)
                case "TIMER", _:
                    return Ok("PASS_THROUGH")
                case _:
                    pass

            match self.event:
                case Some(handle):
                    return handle(context, run.state, event).map(stored)
                case Nothing():
                    action = next((str(item.propvalue) for keymap in modal_map(context, STANDARD).to_list() for item in active(keymap) if item.propvalue in actions and run.matches(item, event)), None)
            match action, event.type:
                case "CANCEL", _:
                    return Ok("CANCELLED")
                case _ if self.gesture is Gesture.TIMED:
                    return Ok("PASS_THROUGH")
                case "APPLY", _:
                    return previewed(run, "FINISHED")
                case ("SNAP" | "SNAP_OFF") as snap, _:
                    return previewed(msgspec.structs.replace(run, snapped=snap == "SNAP"), "RUNNING_MODAL")
                case None, "MOUSEMOVE" | "INBETWEEN_MOUSEMOVE":
                    return previewed(run, "RUNNING_MODAL")
                case _:
                    return Ok("PASS_THROUGH")

        def cancelled(operator: Capturing, context: bpy.types.Context, faults: tuple[Fault, ...]) -> set["rna_enums.OperatorReturnItems"]:
            return body.noted(operator, (*rendered(faults), *rendered(ended(operator, Some(context)).swap().default_value(()))), "CANCELLED")

        def cancel(operator: Capturing, context: bpy.types.Context) -> None:
            cancelled(operator, context, ())

        def stepped(operator: Capturing, context: bpy.types.Context, event: bpy.types.Event) -> set["rna_enums.OperatorReturnItems"]:
            def finish(outcome: "rna_enums.OperatorReturnItems") -> Outcome[set["rna_enums.OperatorReturnItems"]]:
                match outcome:
                    case "FINISHED":
                        return attempted(operator, partial(body.modal_finished, operator, context, partial(ended, operator)))
                    case "CANCELLED":
                        return Ok(cancelled(operator, context, ()))
                    case _:
                        return Ok({outcome})

            return attempted(operator, partial(handled, operator, context, event)).bind(lambda result: result).bind(finish).default_with(lambda faults: cancelled(operator, context, faults))

        @contextmanager
        def released() -> Generator[Outcome[None]]:
            def notified(operator: Capturing) -> None:
                cancelled(operator, bpy.context, ())

            with ExitStack() as cleanup:
                cleanup.callback(hook_draw(STATUSBAR_HT_header, hinted, prepend=True))
                cleanup.callback(lambda: seq.iter(notified)(tuple(runs)))
                yield Ok(None)

        blocking: frozenset[rna_enums.OperatorTypeFlagItems] = frozenset({"BLOCKING"}) if self.gesture.grab.is_some() else frozenset()
        members = {"bl_options": base.bl_options.union(blocking, self.gesture.grab.to_list()), "modal": stepped, "cancel": cancel, "invoke": body.invoking(began)}
        return body.derived(base, members, Capturing), (Tier.OPERATORS, released())


# --- [OPERATIONS] -----------------------------------------------------------------------


def attempted[R](operator: bpy.types.Operator, action: Callable[[], R], /) -> Outcome[R]:
    """Captures callback exceptions before the modal adapter releases native resources."""
    return catch(lambda: (action(),), exception=Exception)().map(lambda result: result[0]).map_error(partial(Fault.of, HostReason.REFUSED, operator.bl_idname))


def modal_map(context: bpy.types.Context, name: str, /) -> Option[bpy.types.KeyMap]:
    return (
        option
        .of_optional(context.window_manager)
        .bind(lambda manager: option.of_optional(manager.keyconfigs.user))
        .bind(lambda user: option.of_optional(user.keymaps.get(name)))
        .map(lambda keymap: keymap.active())
    )


def active(keymap: bpy.types.KeyMap, /) -> Iterator[bpy.types.KeyMapItem]:
    return (item for item in keymap.keymap_items if item.active is True)


def redraw_status(window: bpy.types.Window, /) -> None:
    seq.iter(lambda area: area.tag_redraw())(area for area in window.global_areas if area.type == "STATUSBAR")


def set_cursor(window: bpy.types.Window, owner: Capturing, cursor: "rna_enums.WindowCursorItems", /) -> None:
    window.cursor_modal_set(cursor)
    owner.modal_cursor = monotonic_ns(), cursor


def restore_cursor(window: bpy.types.Window, owner: Capturing, /) -> None:
    match owner.modal_cursor:
        case (started, _):
            owner.modal_cursor = None
            held = (cursor for operator in window.modal_operators if isinstance(operator, Capturing) for cursor in option.of_optional(operator.modal_cursor).to_list())
            match max(held, default=None):
                case None:
                    window.cursor_modal_restore()
                case (earlier, previous) if earlier < started:
                    window.cursor_modal_set(previous)
                case _:
                    pass
        case _:
            pass


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Gesture", "Modal", "Press", "Tick", "Travel"]
