"""Retype, split, isolate, and restore tiled editors across host callbacks."""

from collections.abc import Callable, Mapping
from functools import partial
from typing import Literal, Self, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec
from rasm.editors.resources.theme import Metrics

from rasm.datablocks.operators import OperatorFunction, OperatorValue
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.structs import BpyStruct, RnaOwner, struct_at
from rasm.datablocks.rna.values import Value
from rasm.editors.screens.areas import AreaRef, Edge, Located, reached, retyped, window_screen, windows
from rasm.records.faults import accumulated, Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

_FINISHED: frozenset["rna_enums.OperatorReturnItems"] = frozenset({"FINISHED"})

# --- [TYPES] ----------------------------------------------------------------------------

type Step = Editor | EditorState | Arrangement


class EditorState(msgspec.Struct, frozen=True, kw_only=True):
    """RNA values in dependency order under the active space, or under a region of a type."""

    region: "Option[rna_enums.RegionTypeItems]" = NOTHING
    values: tuple[tuple[Descriptor[bpy.types.Property], Value | bytes | BpyStruct], ...] = ()

    @classmethod
    def of(cls, root: type[BpyStruct], values: Mapping[RnaPath, Value | bytes | BpyStruct], region: "Option[rna_enums.RegionTypeItems]" = NOTHING) -> Outcome[Self]:
        """Resolves values in declaration order."""
        return accumulated(Descriptor.resolve(root, path, bpy.types.Property).map(lambda setting: (setting, value)) for path, value in values.items()).map(
            lambda pairs: cls(region=region, values=pairs)
        )

    def applied(self, at: Located) -> Outcome[Option[Self]]:
        """Writes values under the located context in order, rolling back on refusal or absent owner."""
        match self.region:
            case Some(kind):
                return at.within(kind).to_option().map(lambda target: self._write(target, target.region)).default_value(Ok(NOTHING))
            case _:
                return self._write(at, option.of_optional(at.area.spaces.active))

    def _write(self, at: Located, base: Option[RnaOwner]) -> Outcome[Option[Self]]:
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


class Editor(msgspec.Struct, frozen=True, kw_only=True):
    """Retypes an editor in place, across a split (edge and share), or in a new window."""

    ui_type: str
    state: EditorState = EditorState()
    placement: tuple[Edge, float] | Literal["WINDOW"] | None = None


class Arrangement(msgspec.Struct, frozen=True, kw_only=True):
    """Applies editor changes across host passes with rollback on scheduler discard."""

    at: Located
    steps: tuple[Step, ...] = ()
    use_hide_panels: Option[bool] = NOTHING
    target: Option[AreaRef] = NOTHING
    undo: tuple[Callable[[], Outcome[None]], ...] = ()

    def __post_init__(self) -> None:
        """Captures the originating editor before Blender schedules the first change."""
        if self.target.is_none():
            msgspec.structs.force_setattr(self, "target", self.at.ref)

    def advanced(self) -> Outcome[Option[Self]]:
        """Applies the next editor change under its live window and editor context."""
        match next(iter(self.steps), self.use_hide_panels.to_optional()):
            case None:
                return Ok(NOTHING)
            case Arrangement() as child:
                return child.advanced().map(lambda moved: self._continued(*moved.to_list(), undo=child.undo if moved.is_none() else ()))
            case step:
                return (
                    self.target
                    .bind(Located.resolve)
                    .to_result_with(lambda: Fault.of(Reason.ABSENT, bpy.types.Area, member=self.target.default_value("arrangement editor")))
                    .bind(partial(self._step, step=step))
                )

    def _continued(self, *steps: Step, undo: tuple[Callable[[], Outcome[None]], ...] = ()) -> Option[Self]:
        return Some(msgspec.structs.replace(self, steps=(*steps, *self.steps[1:]), undo=(*self.undo, *undo)))

    def _step(self, at: Located, *, step: EditorState | Editor | bool) -> Outcome[Option[Self]]:
        match step:
            case EditorState() as state:
                return state.applied(at).bind(
                    lambda prior: prior.to_result_with(lambda: Fault.of(Reason.ABSENT, at.area, member=state.region.to_optional() or "active space")).map(
                        lambda held: self._continued(undo=(partial(reached, self.target, held.applied),) if held.values else ())
                    )
                )
            case Editor() as editor:
                placement = editor.placement
                if placement is not None:
                    opened = _float(at) if placement == "WINDOW" else _split(at, *placement)
                    return opened.map(partial(self._placed, editor, at))
                prior_type = at.area.ui_type
                return retyped(editor.ui_type, at).map(
                    lambda prior: self._continued(*((editor.state,) if editor.state.values else ()), undo=tuple(partial(reached, self.target, partial(retyped, prior_type)) for _ in prior.to_list()))
                )
            case bool(hidden):
                return self._maximize(at, hidden=hidden)

    def _placed(self, editor: Editor, source: Located, added: Located) -> Option[Self]:
        child = Arrangement(at=added, steps=(msgspec.structs.replace(editor, placement=None),))
        undo = (
            partial(reached, self.target, partial(_join_split, child.target)) if added.window == source.window else partial(_restore_window, window_screen(added.window), bpy.ops.wm.window_close, {})
        )
        return self._continued(child, undo=(undo,))

    def _maximize(self, at: Located, *, hidden: bool) -> Outcome[Option[Self]]:
        if at.window.screen.show_fullscreen:
            return Error(Fault.of(Reason.UNMET, at.area, member="tiled screen"))
        properties = {"use_hide_panels": hidden}
        operator = bpy.ops.screen.screen_full_area

        def maximized(_: None) -> Option[Self]:
            restore = partial(_restore_window, window_screen(at.window), operator, properties)
            return Some(msgspec.structs.replace(self, use_hide_panels=NOTHING, undo=(*self.undo, restore)))

        return at.run(operator, properties, accept=_FINISHED).map(maximized)

    def reverted(self) -> Outcome[None]:
        """Restores changes from the current editor back to the first acquisition."""
        return accumulated((*(step.reverted() for step in self.steps[:1] if isinstance(step, Arrangement)), *(undo() for undo in reversed(self.undo)))).map(lambda _: None)

    def close(self) -> None:
        """Restores the arrangement when the scheduler discards its continuation."""
        match self.reverted():
            case Error(faults):
                raise RuntimeError("\n".join(fault.message for fault in faults))
            case _:
                pass


# --- [OPERATIONS] -----------------------------------------------------------------------


def _restore_window(owner: tuple[int, int], operator: OperatorFunction, properties: Mapping[str, OperatorValue]) -> Outcome[None]:
    return next((Located(window=window, area=area).run(operator, properties, accept=_FINISHED) for window in windows() if window_screen(window) == owner for area in window.screen.areas[:1]), Ok(None))


def _split(at: Located, side: Edge, share: float) -> Outcome[Located]:
    """Splits a smaller editor off the requested edge and resolves the new area."""
    screen = at.window.screen
    before = frozenset(area.as_pointer() for area in screen.areas)
    if not (0.0 < share < 0.5 and at.area.as_pointer() in before):
        return Error(Fault.of(Reason.OUTSIDE, at.area, share, member="tiled area split share"))
    direction = "HORIZONTAL" if side in {"TOP", "BOTTOM"} else "VERTICAL"
    factor = 1.0 - share if side in {"TOP", "RIGHT"} else share

    def added(_: None) -> Outcome[Located]:
        return next((Ok(Located(window=at.window, area=area)) for area in screen.areas if area.as_pointer() not in before), Error(Fault.of(Reason.ABSENT, screen, member="screen.area_split")))

    return at.run(bpy.ops.screen.area_split, {"direction": direction, "factor": factor}, accept=_FINISHED).bind(added)


def _join_split(added: Option[AreaRef], source: Located) -> Outcome[None]:
    """Joins back only a split that still shares a complete edge with its source."""

    def join(other: Located) -> Outcome[None]:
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

    return reached(added, join)


def _float(at: Located) -> Outcome[Located]:
    before = frozenset(window.as_pointer() for window in windows())

    def located(_: None) -> Outcome[Located]:
        added = tuple(window for window in windows() if window.as_pointer() not in before)
        match added:
            case (window,) if len(window.screen.areas) == 1:
                return Ok(Located(window=window, area=window.screen.areas[0]))
            case _:
                return Error(Fault.of(Reason.ABSENT, bpy.types.Window, member="duplicated editor"))

    return at.run(bpy.ops.screen.area_dupli, context="INVOKE_DEFAULT", accept=_FINISHED).bind(located)


def flipped(located: Located, side: Edge) -> Outcome[None]:
    """Moves the located region to `side` across its axis."""
    axis = next(axis for axis in (("LEFT", "RIGHT"), ("TOP", "BOTTOM")) if side in axis)

    def moved(region: bpy.types.Region) -> Outcome[None]:
        match region.alignment:
            case aligned if aligned == side:
                return Ok(None)
            case aligned if aligned in axis:
                return located.run(bpy.ops.screen.region_flip)
            case aligned:
                return Error(Fault.of(Reason.OUTSIDE, located.area, aligned, member=", ".join(axis)))

    return located.region.to_result_with(partial(Fault.of, Reason.ABSENT, located.area, member="region")).bind(moved)


def quadded(located: Located, *, shown: bool) -> Outcome[None]:
    """Toggles quad view of the located 3D View region when its state differs."""
    match located.area.spaces.active:
        case bpy.types.SpaceView3D(region_quadviews=views):
            return Ok(None) if bool(len(views)) == shown else located.within().bind(lambda at: at.run(bpy.ops.screen.region_quadview))
        case _:
            return Error(Fault.of(Reason.ABSENT, located.area, member=bpy.types.SpaceView3D))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Arrangement", "Editor", "EditorState", "Step", "flipped", "quadded"]
