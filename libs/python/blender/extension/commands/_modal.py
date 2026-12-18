"""Modal invoke form with gesture, preview, timer, rollback, and status hints read from the user's modal keymaps."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from enum import Enum
from functools import partial
from types import MappingProxyType
from typing import ClassVar, Final, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Nothing, Ok, Option, option, Some
from expression.collections import Block, seq
from expression.extra.result import catch
import msgspec

from rasm.records import accumulated, Fault, Outcome, Reason

from ..data._lifecycle.registration import Acquisitions, Tier
from ..data._lifecycle.reports import Refusal, rendered
from ..data._rna.paths import root_in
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
        """Holds the modal cursor and the grab flag, Nothing where the gesture shows or declares none, with the blocking and grab operator flags they set."""
        self.cursor: Option[rna_enums.WindowCursorItems] = option.of_optional(cursor)
        self.grab: Option[rna_enums.OperatorTypeFlagItems] = option.of_optional(grab)
        self.options: frozenset[rna_enums.OperatorTypeFlagItems] = frozenset(("BLOCKING", *self.grab.to_list()) if self.cursor.is_some() else self.grab.to_list())


# --- [CONSTANTS] ------------------------------------------------------------------------

_STANDARD: Final = "Standard Modal Map"
_TRANSFORM: Final = "Transform Modal Map"
_MODIFIERS: Final[tuple[tuple[tuple[str, ...], Callable[[bpy.types.Event | bpy.types.KeyMapItem], int]], ...]] = (
    (("LEFT_SHIFT", "RIGHT_SHIFT"), lambda held: held.shift),
    (("LEFT_CTRL", "RIGHT_CTRL"), lambda held: held.ctrl),
    (("LEFT_ALT", "RIGHT_ALT"), lambda held: held.alt),
    (("OSKEY",), lambda held: held.oskey),
    (("HYPER",), lambda held: held.hyper),
)
_BUTTONS: Final = frozenset({"LEFTMOUSE", "MIDDLEMOUSE", "RIGHTMOUSE", "BUTTON4MOUSE", "BUTTON5MOUSE", "BUTTON6MOUSE", "BUTTON7MOUSE"})
_WHEELS: Final = MappingProxyType({"WHEELINMOUSE": ("WHEELUPMOUSE", "WHEELDOWNMOUSE"), "WHEELOUTMOUSE": ("WHEELDOWNMOUSE", "WHEELUPMOUSE")})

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


class _Tick[S](msgspec.Struct, frozen=True, kw_only=True):
    """Timer interval and state step, Nothing finishing, with the done fraction of a state the host progress cursor shows."""

    interval: float
    body: Callable[[bpy.types.Context, S, float], Outcome[Option[S]]]
    progress: Option[Callable[[S], float]] = NOTHING


class _Run[S](msgspec.Struct, frozen=True, kw_only=True):
    """Live run with rollback snapshot, held resources, and event types pressed since it began."""

    initial: S
    state: S
    manager: bpy.types.WindowManager
    window: bpy.types.Window
    workspace: bpy.types.WorkSpace
    area: bpy.types.Area | None
    region: bpy.types.Region | None
    press: Press
    ticking: Option[tuple[_Tick[S], bpy.types.Timer]]
    draw_status: Callable[[bpy.types.Header, bpy.types.Context], None]
    text: Option[str] = NOTHING
    elapsed: float = 0.0
    snapped: bool = False
    pressed: frozenset["rna_enums.EventTypeItems"] = frozenset()


class Modal[S](msgspec.Struct, frozen=True, kw_only=True):
    """Native modal lifetime with preview, cancel rollback, and context-free disposal, running body once the run applies."""

    asks: ClassVar[bool] = False
    begin: Callable[[bpy.types.Context, Travel], Outcome[S]]
    gesture: Gesture = Gesture.TIMED
    preview: Callable[[bpy.types.Context, S, Travel], Outcome[Option[str]]] = lambda _context, _state, _travel: Ok(NOTHING)
    restore: Callable[[bpy.types.Context, S], Outcome[None]] = lambda _context, _state: Ok(None)
    tick: Option[_Tick[S]] = NOTHING
    status: Option[Callable[[bpy.types.UILayout, S], None]] = NOTHING
    event: Option[Callable[[bpy.types.Context, S, bpy.types.Event], Outcome[tuple[S, "rna_enums.OperatorReturnItems"]]]] = NOTHING
    release: Option[Callable[[S], Outcome[None]]] = NOTHING

    def classed[T: bpy.types.PropertyGroup](self, body: Body[T], base: type[bpy.types.Operator], /) -> Acquisitions:
        """Derives native callbacks and disposes live runs before class unregistration."""
        runs: dict[bpy.types.Operator, _Run[S]] = {}

        def proposed(item: bpy.types.KeyMapItem, /) -> str:
            """Returns the modal action a modal keymap item names, which the stubs type as the placeholder item of its per-keymap enum."""
            return item.propvalue

        def modal_map(context: bpy.types.Context, name: str, /) -> Option[bpy.types.KeyMap]:
            """Returns a modal keymap of the user keyconfig, which Python operators read and cannot replace."""
            return root_in(bpy.types.WindowManager, context).bind(lambda manager: option.of_optional(manager.keyconfigs.user)).bind(lambda user: option.of_optional(user.keymaps.get(name)))

        def active(context: bpy.types.Context, name: str, /) -> Block[bpy.types.KeyMapItem]:
            """Returns the active items of a user modal keymap in keymap order."""
            return Block.of_seq(item for keymap in modal_map(context, name).to_list() for item in keymap.keymap_items if bool(item.active))

        def precision(context: bpy.types.Context, event: bpy.types.Event, pressed: frozenset["rna_enums.EventTypeItems"], /) -> bool:
            """Checks whether a key of the user's transform precision items is held, a modifier key held as its event flag reports."""
            return any(proposed(item) == "PRECISION" and (item.type in pressed or any(item.type in keys and read(event) for keys, read in _MODIFIERS)) for item in active(context, _TRANSFORM))

        def hinted(operator: bpy.types.Operator, header: bpy.types.Header, context: bpy.types.Context) -> None:
            """Draws the status bar of a live run: user chords in action order, the user precision chord on a grabbed drag, and run state."""
            run = runs[operator]
            items = (
                *(
                    first[action.identifier]
                    for keymap in modal_map(context, _STANDARD).to_list()
                    for first in ({proposed(item): item for item in reversed(keymap.keymap_items) if bool(item.active)},)
                    for action in keymap.modal_event_values
                    if action.identifier in first and (action.identifier == "CANCEL" if self.gesture is Gesture.TIMED else action.identifier != "SNAP_OFF")
                ),
                *self.gesture.grab.bind(lambda _: active(context, _TRANSFORM).filter(lambda item: proposed(item) == "PRECISION").try_head()).to_list(),
            )
            match header.layout:
                case None:
                    pass
                case layout:
                    seq.iter(lambda item: layout.template_event_from_keymap_item(item, text=bpy.types.UILayout.enum_item_name(item, "propvalue", item.propvalue)))(items)
                    seq.iter(lambda text: layout.label(text=text))(run.text.to_list())
                    seq.iter(lambda draw: draw(layout, run.state))(self.status.to_list())

        def began(operator: bpy.types.Operator, context: bpy.types.Context, event: bpy.types.Event) -> Outcome[set["rna_enums.OperatorReturnItems"]]:
            """Returns RUNNING_MODAL once the host holds the modal handler, restoring what `begin` wrote when the host refuses the handler."""
            match context:
                case bpy.types.Context(
                    window_manager=bpy.types.WindowManager() as manager, window=bpy.types.Window(workspace=workspace) as window, preferences=bpy.types.Preferences(inputs=inputs, system=system)
                ):
                    threshold = inputs.drag_threshold if event.type not in _BUTTONS else inputs.drag_threshold_tablet if event.is_tablet else inputs.drag_threshold_mouse
                    x, y = (event.mouse_prev_press_x, event.mouse_prev_press_y) if event.value == "CLICK_DRAG" else (event.mouse_x, event.mouse_y)
                    press = Press(x=x, y=y, threshold=int(threshold * system.ui_scale))
                case _:
                    return Error(Fault.of(Reason.ABSENT, context, member="window"))
            match self.begin(context, press.travel(event, snapped=False, precise=precision(context, event, frozenset()))):
                case Error() as refused:
                    return refused
                case Ok(state) if not manager.modal_handler_add(operator):
                    undone = accumulated((self.restore(context, state), *(release(state) for release in self.release.to_list())))
                    return Error((*Fault.of(Reason.FAILED, "WindowManager.modal_handler_add"), *undone.swap().default_value(())))
                case Ok(state):
                    run = runs[operator] = _Run(
                        initial=state,
                        state=state,
                        manager=manager,
                        window=window,
                        workspace=workspace,
                        area=context.area,
                        region=context.region,
                        press=press,
                        ticking=self.tick.map(lambda tick: (tick, manager.event_timer_add(tick.interval, window=window))),
                        draw_status=lambda header, context: hinted(operator, header, context),
                    )
                    seq.iter(window.cursor_modal_set)(self.gesture.cursor.to_list())
                    match self.tick.bind(lambda tick: tick.progress):
                        case Some(progress):
                            manager.progress_begin(0.0, 1.0)
                            manager.progress_update(progress(state))
                        case Nothing():
                            pass
                    workspace.status_text_set(run.draw_status)
                    return Ok({"RUNNING_MODAL"})

        def ended(operator: bpy.types.Operator, rollback: Option[bpy.types.Context] = NOTHING) -> Outcome[None]:
            """Disposes the run, restoring its snapshot when the native host supplies a cancellation context."""

            def released(run: _Run[S], action: Callable[[_Run[S]], None]) -> Outcome[None]:
                return catch(action, exception=ReferenceError)(run).map_error(partial(Fault.of, Refusal.REFUSED, operator.bl_idname))

            match runs.pop(operator, None):
                case None:
                    return Ok(None)
                case run:
                    return accumulated((
                        *(self.restore(context, run.initial) for context in rollback.to_list()),
                        *(release(run.state) for release in self.release.to_list()),
                        *(released(run, lambda held: held.window.cursor_modal_restore()) for _ in self.gesture.cursor.to_list()),
                        released(run, lambda held: held.workspace.status_text_set(None)),
                        *(released(run, lambda held: held.manager.event_timer_remove(timer)) for _, timer in run.ticking.to_list()),
                        *(released(run, lambda held: held.manager.progress_end()) for tick, _ in run.ticking.to_list() for _ in tick.progress.to_list()),
                    )).map(lambda _: None)

        def handled(operator: bpy.types.Operator, context: bpy.types.Context, event: bpy.types.Event) -> Outcome["rna_enums.OperatorReturnItems"]:
            """Returns event outcome, matching modal items against the keys held before the event and precision against the keys held after it."""
            prior = runs.get(operator)
            if prior is None:
                return Ok("CANCELLED")
            match any(origin is not None and origin != current for origin, current in ((prior.window, context.window), (prior.area, context.area), (prior.region, context.region))):
                case True:
                    return Ok("CANCELLED")
                case False:
                    pass
            held = prior.pressed - {event.type} if event.value == "RELEASE" else prior.pressed
            run = runs[operator] = msgspec.structs.replace(prior, pressed=held | {event.type} if event.value == "PRESS" else held)

            def stored(current: _Run[S], outcome: "rna_enums.OperatorReturnItems") -> "rna_enums.OperatorReturnItems":
                runs[operator] = current
                return outcome

            def previewed(current: _Run[S], outcome: "rna_enums.OperatorReturnItems") -> Outcome["rna_enums.OperatorReturnItems"]:
                runs[operator] = current
                travel = current.press.travel(event, snapped=current.snapped, precise=precision(context, event, current.pressed))
                return self.preview(context, current.state, travel).map(lambda text: stored(msgspec.structs.replace(current, text=text), outcome))

            def ticked(tick: _Tick[S], elapsed: float) -> Outcome["rna_enums.OperatorReturnItems"]:
                match tick.body(context, run.state, elapsed):
                    case Ok(Some(state)):
                        seq.iter(lambda progress: run.manager.progress_update(progress(state)))(tick.progress.to_list())
                        return previewed(msgspec.structs.replace(run, state=state, elapsed=elapsed), "RUNNING_MODAL")
                    case Ok():
                        return Ok("FINISHED")
                    case Error(faults):
                        return Error(faults)

            run.workspace.status_text_set(run.draw_status)
            match self.event:
                case Some(handle):
                    return handle(context, run.state, event).map(lambda result: stored(msgspec.structs.replace(run, state=result[0]), result[1]))
                case Nothing():
                    action = (
                        root_in(bpy.types.Preferences, context).bind(lambda preferences: active(context, _STANDARD).filter(partial(_matched, preferences.inputs, event, held)).try_head()).map(proposed)
                    )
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

                restored = catch(rollback, exception=Exception)().map_error(partial(Fault.of, Refusal.REFUSED, operator.bl_idname))
                body.noted(operator, rendered(accumulated((restored, ended(operator))).swap().default_value(())), "CANCELLED")

            with ExitStack() as cleanup:
                cleanup.callback(lambda: seq.iter(notified)(tuple(runs)))
                yield Ok(None)

        members = {"bl_options": base.bl_options | self.gesture.options, "modal": stepped, "cancel": cancel, "invoke": body.invoking(began)}
        return body.derived(base, members), (Tier.OPERATORS, released())


# --- [OPERATIONS] -----------------------------------------------------------------------


def _matched(inputs: bpy.types.PreferencesInput, event: bpy.types.Event, held: frozenset["rna_enums.EventTypeItems"], item: bpy.types.KeyMapItem, /) -> bool:
    """Checks whether active modal item matches event as `wm_eventmatch` does, its key modifier among the keys held and wheel zoom inverted or not."""
    return (item.repeat or not event.is_repeat) and (
        (item.type == "TEXTINPUT" and event.value == "PRESS" and bool(event.unicode))
        or (
            _WHEELS.get(item.type, (item.type, item.type))[inputs.invert_zoom_wheel] == event.type
            and item.value in {"ANY", event.value}
            and (item.value != "CLICK_DRAG" or item.direction in {"ANY", event.direction})
            and all(read(item) in {-1, read(event)} or event.type in keys for keys, read in _MODIFIERS)
            and (item.key_modifier == "NONE" or item.key_modifier in held)
        )
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Gesture", "Modal", "Press", "Travel"]
