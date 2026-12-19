"""Modal invoke form with gesture, exported timer tick, cursor region routing, rollback, and one-shot status bar lifecycle."""

from collections.abc import Callable, Generator, Iterator
from contextlib import contextmanager, ExitStack
from enum import Enum
from functools import partial
from typing import ClassVar, Final, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Nothing, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, Reason

from ..data.lifecycle.acquisitions import Tier
from ..data.lifecycle.registration import Acquisitions
from ..data.rna.paths import root_in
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
    ticking: Option[tuple[Tick[S], bpy.types.Timer]]
    text: Option[str] = NOTHING
    elapsed: float = 0.0
    snapped: bool = False
    pressed: frozenset["rna_enums.EventTypeItems"] = frozenset()

    def presented(self, context: bpy.types.Context, /, *, cursor_region: bool) -> bool:
        """Whether an event reached the run's window and area and its region when fixed."""
        scope = ((self.window, context.window), (self.area, context.area), (None if cursor_region else self.region, context.region))
        return all(origin is None or origin == current for origin, current in scope)

    def matches(self, item: bpy.types.KeyMapItem, event: bpy.types.Event, /) -> bool:
        """Matches an active modal action against the gesture and its held modifiers."""
        return (
            item.type == event.type
            and item.value in {"ANY", event.value}
            and (item.repeat or not event.is_repeat)
            and (item.value != "CLICK_DRAG" or item.direction in {"ANY", event.direction})
            and (item.key_modifier == "NONE" or item.key_modifier in self.pressed)
            and (item.any or all(read(item) in {-1, read(event)} for _, read in MODIFIERS))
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
    """Native modal lifetime with preview, cancel rollback, cursor routing, and one-shot status bar install/clear."""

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
        runs: dict[bpy.types.Operator, ModalRun[S]] = {}
        active_cursor = self.cursor.or_else(self.gesture.cursor)

        def modal_map(context: bpy.types.Context, name: str, /) -> Option[bpy.types.KeyMap]:
            return root_in(bpy.types.WindowManager, context).bind(lambda manager: option.of_optional(manager.keyconfigs.user)).bind(lambda user: option.of_optional(user.keymaps.get(name)))

        def active(keymap: bpy.types.KeyMap, /) -> Iterator[tuple[str, bpy.types.KeyMapItem]]:
            return ((item.propvalue, item) for item in keymap.keymap_items if item.active is True)

        def modifiers(context: bpy.types.Context) -> Iterator[bpy.types.KeyMapItem]:
            return (item for keymap in modal_map(context, "Transform Modal Map").to_list() for action, item in active(keymap) if action == "PRECISION")

        def precision(context: bpy.types.Context, event: bpy.types.Event, pressed: frozenset["rna_enums.EventTypeItems"], /) -> bool:
            return any(item.type in pressed or any(item.type in keys and read(event) for keys, read in MODIFIERS) for item in modifiers(context))

        def hinted(operator: bpy.types.Operator, header: bpy.types.Header, context: bpy.types.Context) -> None:
            run = runs[operator]
            items = (
                *(
                    first[action]
                    for keymap in modal_map(context, STANDARD).to_list()
                    for first in (dict(reversed(tuple(active(keymap)))),)
                    for event in keymap.modal_event_values
                    for action in (event.identifier,)
                    if action in first and (action == "CANCEL" if self.gesture is Gesture.TIMED else action != "SNAP_OFF")
                ),
                *self.gesture.grab.bind(lambda _: option.of_optional(next(modifiers(context), None))).to_list(),
            )
            match header.layout:
                case None:
                    pass
                case layout:
                    seq.iter(lambda item: layout.template_event_from_keymap_item(item, text=bpy.types.UILayout.enum_item_name(item, "propvalue", item.propvalue)))(items)
                    seq.iter(lambda text: layout.label(text=text))(run.text.to_list())
                    seq.iter(lambda draw: draw(layout, run.state))(self.status.to_list())

        def began(operator: bpy.types.Operator, context: bpy.types.Context, event: bpy.types.Event) -> Outcome[set["rna_enums.OperatorReturnItems"]]:
            """Installs modal handler, optional `use_cursor_region`, modal cursor, progress, and status bar once."""
            match context:
                case bpy.types.Context(
                    window_manager=bpy.types.WindowManager() as manager, window=bpy.types.Window(workspace=workspace) as window, preferences=bpy.types.Preferences(inputs=inputs, system=system)
                ):
                    threshold = inputs.drag_threshold if event.type not in BUTTONS else inputs.drag_threshold_tablet if event.is_tablet else inputs.drag_threshold_mouse
                    x, y = (event.mouse_prev_press_x, event.mouse_prev_press_y) if event.value == "CLICK_DRAG" else (event.mouse_x, event.mouse_y)
                    press = Press(x=x, y=y, threshold=int(threshold * system.ui_scale))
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
                case Ok(state) if not manager.modal_handler_add(operator):
                    undone = accumulated((self.restore(context, state), *(release(state) for release in self.release.to_list())))
                    return Error((*Fault.of(Reason.FAILED, "WindowManager.modal_handler_add"), *undone.swap().default_value(())))
                case Ok(state):
                    runs[operator] = ModalRun(
                        initial=state,
                        state=state,
                        manager=manager,
                        window=window,
                        workspace=workspace,
                        area=context.area,
                        region=context.region,
                        press=press,
                        ticking=self.tick.map(lambda tick: (tick, manager.event_timer_add(tick.interval, window=window))),
                    )
                    seq.iter(window.cursor_modal_set)(active_cursor.to_list())
                    match self.tick.bind(lambda tick: tick.progress):
                        case Some(progress):
                            manager.progress_begin(0.0, 1.0)
                            manager.progress_update(progress(state))
                        case Nothing():
                            pass
                    workspace.status_text_set(lambda header, context: hinted(operator, header, context))
                    return Ok({"RUNNING_MODAL"})

        def ended(operator: bpy.types.Operator, rollback: Option[bpy.types.Context] = NOTHING) -> Outcome[None]:
            """Disposes the run, clearing status text and restoring cursor/timer/progress once."""

            def released(run: ModalRun[S], action: Callable[[ModalRun[S]], None]) -> Outcome[None]:
                return catch(action, exception=ReferenceError)(run).map_error(partial(Fault.of, HostReason.REFUSED, operator.bl_idname))

            match runs.pop(operator, None):
                case None:
                    return Ok(None)
                case run:
                    return accumulated((
                        *(self.restore(context, run.initial) for context in rollback.to_list()),
                        *(release(run.state) for release in self.release.to_list()),
                        *(released(run, lambda held: held.window.cursor_modal_restore()) for _ in active_cursor.to_list()),
                        released(run, lambda held: held.workspace.status_text_set(None)),
                        *(released(run, lambda held: held.manager.event_timer_remove(timer)) for _, timer in run.ticking.to_list()),
                        *(released(run, lambda held: held.manager.progress_end()) for tick, _ in run.ticking.to_list() for _ in tick.progress.to_list()),
                    )).map(lambda _: None)

        def handled(operator: bpy.types.Operator, context: bpy.types.Context, event: bpy.types.Event) -> Outcome["rna_enums.OperatorReturnItems"]:
            """Resolves modal actions from the active map without polling for an operator id on action-only items."""
            match runs.get(operator):
                case ModalRun() as prior if prior.presented(context, cursor_region=self.use_cursor_region):
                    run = runs[operator] = prior.pressed_at(event)
                case _:
                    return Ok("CANCELLED")

            def stored(current: ModalRun[S], outcome: "rna_enums.OperatorReturnItems") -> "rna_enums.OperatorReturnItems":
                runs[operator] = current
                return outcome

            def previewed(current: ModalRun[S], outcome: "rna_enums.OperatorReturnItems") -> Outcome["rna_enums.OperatorReturnItems"]:
                runs[operator] = current
                travel = current.press.travel(event, snapped=current.snapped, precise=precision(context, event, current.pressed))

                def updated(text: Option[str]) -> "rna_enums.OperatorReturnItems":
                    areas = current.window.screen.areas if text != current.text else ()
                    seq.iter(lambda area: area.tag_redraw())(area for area in areas if area.type == "STATUSBAR")
                    return stored(msgspec.structs.replace(current, text=text), outcome)

                return self.preview(context, current.state, travel).map(updated)

            def ticked(tick: Tick[S], elapsed: float) -> Outcome["rna_enums.OperatorReturnItems"]:
                match tick.body(context, run.state, elapsed):
                    case Ok(Some(state)):
                        seq.iter(lambda progress: run.manager.progress_update(progress(state)))(tick.progress.to_list())
                        return previewed(msgspec.structs.replace(run, state=state, elapsed=elapsed), "RUNNING_MODAL")
                    case Ok():
                        return Ok("FINISHED")
                    case Error(faults):
                        return Error(faults)

            match self.event:
                case Some(handle):
                    return handle(context, run.state, event).map(lambda result: stored(msgspec.structs.replace(run, state=result[0]), result[1]))
                case Nothing():
                    action = option.of_optional(next((name for keymap in modal_map(context, STANDARD).to_list() for name, item in active(keymap) if run.matches(item, event)), None))
            match action, event.type, run.ticking:
                case Some("CANCEL"), _, _:
                    return Ok("CANCELLED")
                case Nothing(), "TIMER", Some((tick, timer)) if (elapsed := timer.time_duration) != run.elapsed:
                    return ticked(tick, elapsed)
                case Nothing(), "TIMER", _:
                    return Ok("PASS_THROUGH")
                case _ if self.gesture is Gesture.TIMED:
                    return Ok("PASS_THROUGH")
                case Some("APPLY"), _, _:
                    return previewed(run, "FINISHED")
                case Some(("SNAP" | "SNAP_OFF") as snap), _, _:
                    return previewed(msgspec.structs.replace(run, snapped=snap == "SNAP"), "RUNNING_MODAL")
                case Nothing(), "MOUSEMOVE" | "INBETWEEN_MOUSEMOVE", _:
                    return previewed(run, "RUNNING_MODAL")
                case _:
                    return Ok("RUNNING_MODAL")

        def cancelled(operator: bpy.types.Operator, context: bpy.types.Context, faults: tuple[Fault, ...]) -> set["rna_enums.OperatorReturnItems"]:
            return body.noted(operator, (*rendered(faults), *rendered(ended(operator, Some(context)).swap().default_value(()))), "CANCELLED")

        def cancel(operator: bpy.types.Operator, context: bpy.types.Context) -> None:
            cancelled(operator, context, ())

        def stepped(operator: bpy.types.Operator, context: bpy.types.Context, event: bpy.types.Event) -> set["rna_enums.OperatorReturnItems"]:
            match handled(operator, context, event):
                case Ok("FINISHED"):
                    return body.modal_finished(operator, context, partial(ended, operator))
                case Ok("CANCELLED"):
                    return cancelled(operator, context, ())
                case Ok(outcome):
                    return {outcome}
                case Error(faults):
                    return cancelled(operator, context, faults)

        @contextmanager
        def released() -> Generator[Outcome[None]]:
            def notified(operator: bpy.types.Operator) -> None:
                run = runs[operator]

                def rollback() -> Outcome[None]:
                    with bpy.context.temp_override(window=run.window, area=run.area, region=run.region):
                        return self.restore(bpy.context, run.initial)

                restored = catch(rollback, exception=Exception)().map_error(partial(Fault.of, HostReason.REFUSED, operator.bl_idname))
                body.noted(operator, rendered(accumulated((restored, ended(operator))).swap().default_value(())), "CANCELLED")

            with ExitStack() as cleanup:
                cleanup.callback(lambda: seq.iter(notified)(tuple(runs)))
                yield Ok(None)

        blocking: frozenset[rna_enums.OperatorTypeFlagItems] = frozenset({"BLOCKING"}) if active_cursor.is_some() else frozenset()
        members = {"bl_options": base.bl_options.union(blocking, self.gesture.grab.to_list()), "modal": stepped, "cancel": cancel, "invoke": body.invoking(began)}
        return body.derived(base, members), (Tier.OPERATORS, released())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Gesture", "Modal", "Press", "Tick", "Travel"]
