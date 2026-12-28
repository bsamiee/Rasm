"""Change which editors a screen shows, over as many host passes as Blender needs, and put them back."""

from collections.abc import Callable, Mapping
from functools import partial
from typing import Literal, Self, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec

from rasm.datablocks.operators import OperatorFunction, OperatorValue
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.structs import BpyStruct, RnaOwner, struct_at
from rasm.datablocks.rna.values import Value
from rasm.editors.screens.areas import AreaRef, Edge, EditorArea, open_windows, window_screen
from rasm.editors.theme import Metrics
from rasm.records.faults import accumulated, Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

_FINISHED: frozenset["rna_enums.OperatorReturnItems"] = frozenset({"FINISHED"})

# --- [TYPES] ----------------------------------------------------------------------------


class EditorState(msgspec.Struct, frozen=True, kw_only=True):
    """Settings of an area's editor, or of its region of one type, in the order they depend on each other."""

    region: "rna_enums.RegionTypeItems | None" = None
    values: tuple[tuple[Descriptor[bpy.types.Property], Value | bytes | BpyStruct], ...] = ()

    @classmethod
    def of(cls, root: type[BpyStruct], values: Mapping[RnaPath, Value | bytes | BpyStruct], region: "rna_enums.RegionTypeItems | None" = None) -> Outcome[Self]:
        """Resolves each setting of a space or region class."""
        return accumulated(Descriptor.resolve(root, path, bpy.types.Property).map(lambda setting: (setting, value)) for path, value in values.items()).map(
            lambda pairs: cls(region=region, values=pairs)
        )

    def applied(self, at: EditorArea) -> Outcome[Option[Self]]:
        """Writes the settings and returns the state they replaced, Nothing where the area has no such editor or region. A refusal undoes the earlier writes."""
        match self.region:
            case None:
                return self._written(at, option.of_optional(at.area.spaces.active))
            case kind:
                return at.within(kind).to_option().map(lambda target: self._written(target, target.region)).default_value(Ok(NOTHING))

    def _written(self, at: EditorArea, base: Option[RnaOwner]) -> Outcome[Option[Self]]:
        changes = list[tuple[RnaOwner, Descriptor[bpy.types.Property], Value | BpyStruct]]()
        with at.override:
            for setting, value in self.values:
                owner = base.filter(lambda held: isinstance(held, setting.root)).bind(lambda held: struct_at(held, setting.owner))
                match change := owner.map(lambda held: (held, setting.write(held, value))):
                    case Some((held, Ok(prior))):
                        changes.extend((held, setting, previous) for previous in prior.to_list())
                    case _:
                        failed = change.map(lambda pair: pair[1].map(lambda _: None)).default_value(Ok(None))
                        return accumulated((failed, *(descriptor.write(held, previous) for held, descriptor, previous in reversed(changes)))).map(lambda _: NOTHING)
        return Ok(Some(msgspec.structs.replace(self, values=tuple((setting, previous) for _, setting, previous in reversed(changes)))))


class EditorPlacement(msgspec.Struct, frozen=True, kw_only=True):
    """An editor type with its settings, shown in the area itself, in a share split off one edge, or in a new window."""

    ui_type: str
    state: EditorState = EditorState()
    where: tuple[Edge, float] | Literal["WINDOW"] | None = None


class Arrangement(msgspec.Struct, frozen=True, kw_only=True):
    """Editors and settings applied to one area in order, filling the window at the end when asked. `Scheduler.queued` runs it, and discarding it restores the screen."""

    at: EditorArea
    steps: "tuple[EditorPlacement | EditorState | Arrangement, ...]" = ()
    fill: Literal["MAXIMIZED", "FULLSCREEN"] | None = None
    target: Option[AreaRef] = NOTHING
    undo: tuple[Callable[[], Outcome[None]], ...] = ()

    def __post_init__(self) -> None:
        """Holds the area's identity before the first change replaces its structs."""
        if self.target.is_none():
            msgspec.structs.force_setattr(self, "target", self.at.ref)

    # --- [STEPS]

    def advanced(self) -> Outcome[Option[Self]]:
        """Applies the next change and returns what is left of the arrangement."""
        match next(iter(self.steps), self.fill):
            case None:
                return Ok(NOTHING)
            case Arrangement() as child:
                return child.advanced().map(lambda moved: self._continued(*moved.to_list(), undo=child.undo if moved.is_none() else ()))
            case step:
                return (
                    self.target
                    .bind(AreaRef.resolve)
                    .to_result_with(lambda: Fault.of(Reason.ABSENT, bpy.types.Area, member=self.target.default_value("arrangement editor")))
                    .bind(partial(self._step, step))
                )

    def _continued(self, *steps: "EditorPlacement | EditorState | Arrangement", undo: tuple[Callable[[], Outcome[None]], ...] = ()) -> Option[Self]:
        return Some(msgspec.structs.replace(self, steps=(*steps, *self.steps[1:]), undo=(*self.undo, *undo)))

    def _step(self, step: EditorState | EditorPlacement | Literal["MAXIMIZED", "FULLSCREEN"], at: EditorArea) -> Outcome[Option[Self]]:
        match step:
            case EditorState() as state:
                return state.applied(at).bind(
                    lambda prior: prior.to_result_with(lambda: Fault.of(Reason.ABSENT, at.area, member=state.region or "active space")).map(
                        lambda held: self._continued(undo=(partial(_undone, self.target, held.applied),) if held.values else ())
                    )
                )
            case EditorPlacement(where="WINDOW") as editor:
                return _opened(at).map(partial(self._placed, editor, at))
            case EditorPlacement(where=(side, share)) as editor:
                return _split(at, side, share).map(partial(self._placed, editor, at))
            case EditorPlacement() as editor:
                prior_type = at.area.ui_type
                return at.retyped(editor.ui_type).map(
                    lambda prior: self._continued(
                        *((editor.state,) if editor.state.values else ()), undo=tuple(partial(_undone, self.target, lambda live: live.retyped(prior_type)) for _ in prior.to_list())
                    )
                )
            case fill:
                return self._filled(at, {"use_hide_panels": fill == "FULLSCREEN"})

    def _placed(self, editor: EditorPlacement, source: EditorArea, added: EditorArea) -> Option[Self]:
        child = Arrangement(at=added, steps=(msgspec.structs.replace(editor, where=None),))
        undo = partial(_undone, self.target, partial(_joined, child.target)) if added.window == source.window else partial(_run_in_window, window_screen(added.window), bpy.ops.wm.window_close, {})
        return self._continued(child, undo=(undo,))

    def _filled(self, at: EditorArea, properties: Mapping[str, bool]) -> Outcome[Option[Self]]:
        if at.window.screen.show_fullscreen:
            return Error(Fault.of(Reason.UNMET, at.area, member="tiled screen"))
        operator = bpy.ops.screen.screen_full_area
        return at.run(operator, properties, accept=_FINISHED).map(
            lambda _: Some(msgspec.structs.replace(self, fill=None, undo=(*self.undo, partial(_run_in_window, window_screen(at.window), operator, properties))))
        )

    # --- [RELEASE]

    def reverted(self) -> Outcome[None]:
        """Undoes every change made so far, last first."""
        return accumulated((*(step.reverted() for step in self.steps[:1] if isinstance(step, Arrangement)), *(undo() for undo in reversed(self.undo)))).map(lambda _: None)

    def close(self) -> None:
        """Restores the screen when the scheduler discards the arrangement before its end."""
        match self.reverted():
            case Error(faults):
                raise RuntimeError("\n".join(fault.message for fault in faults))
            case _:
                pass


# --- [OPERATIONS] -----------------------------------------------------------------------


def _undone[T](ref: Option[AreaRef], revert: Callable[[EditorArea], Outcome[T]]) -> Outcome[None]:
    return ref.bind(AreaRef.resolve).map(lambda at: revert(at).map(lambda _: None)).default_value(Ok(None))


def _run_in_window(owner: tuple[int, int], operator: OperatorFunction, properties: Mapping[str, OperatorValue]) -> Outcome[None]:
    held = next((EditorArea(window=window, area=area) for window in open_windows() if window_screen(window) == owner for area in window.screen.areas[:1]), None)
    return Ok(None) if held is None else held.run(operator, properties, accept=_FINISHED)


def _split(at: EditorArea, side: Edge, share: float) -> Outcome[EditorArea]:
    screen = at.window.screen
    before = frozenset(area.as_pointer() for area in screen.areas)
    if not (0.0 < share < 0.5 and at.area.as_pointer() in before):
        return Error(Fault.of(Reason.OUTSIDE, at.area, share, member="tiled area split share"))
    direction = "HORIZONTAL" if side in {"TOP", "BOTTOM"} else "VERTICAL"
    factor = 1.0 - share if side in {"TOP", "RIGHT"} else share

    def added(_: None) -> Outcome[EditorArea]:
        return next((Ok(EditorArea(window=at.window, area=area)) for area in screen.areas if area.as_pointer() not in before), Error(Fault.of(Reason.ABSENT, screen, member="screen.area_split")))

    return at.run(bpy.ops.screen.area_split, {"direction": direction, "factor": factor}, accept=_FINISHED).bind(added)


def _joined(added: Option[AreaRef], source: EditorArea) -> Outcome[None]:
    """Joins a split back while it still shares a whole edge with its source."""

    def join(other: EditorArea) -> Outcome[None]:
        a, b = source.area, other.area
        metrics = Metrics.read()
        gap = 2 * int(max(metrics.preferences.view.border_width, 1) * metrics.scale) - 1
        adjacent = source.window == other.window and any(
            at == other_at and size == other_size and max(across, other_across) - min(across + span, other_across + other_span) == gap
            for at, other_at, size, other_size, across, other_across, span, other_span in (
                (a.x, b.x, a.width, b.width, a.y, b.y, a.height, b.height),
                (a.y, b.y, a.height, b.height, a.x, b.x, a.width, b.width),
            )
        )
        return (
            Ok(adjacent)
            .filter(bool, Fault.of(Reason.UNMET, a, b, member="shared split edge"))
            .bind(lambda _: source.run(bpy.ops.screen.area_join, {"source_xy": (a.x + a.width // 2, a.y + a.height // 2), "target_xy": (b.x + b.width // 2, b.y + b.height // 2)}, accept=_FINISHED))
        )

    return _undone(added, join)


def _opened(at: EditorArea) -> Outcome[EditorArea]:
    before = frozenset(window.as_pointer() for window in open_windows())

    def found(_: None) -> Outcome[EditorArea]:
        match tuple(window for window in open_windows() if window.as_pointer() not in before):
            case (window,) if len(window.screen.areas) == 1:
                return Ok(EditorArea(window=window, area=window.screen.areas[0]))
            case _:
                return Error(Fault.of(Reason.ABSENT, bpy.types.Window, member="duplicated editor"))

    return at.run(bpy.ops.screen.area_dupli, context="INVOKE_DEFAULT", accept=_FINISHED).bind(found)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Arrangement", "EditorPlacement", "EditorState"]
