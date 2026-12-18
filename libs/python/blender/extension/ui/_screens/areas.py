"""Editor areas and regions of window screens."""

from collections.abc import Callable, Iterable, Mapping
from functools import partial
from itertools import chain
from typing import Literal, Self, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Nothing, Ok, Option, option, Some, try_downcast
from expression.collections import seq
import msgspec
import numpy

from rasm.records import accumulated, combined, Fault, Outcome, Reason

from ...commands.operators import called, Operation, Setting
from ...data.rna.conditions import Condition, satisfied
from ...data.rna.descriptors import Descriptor, Value, written
from ...data.rna.paths import Native, RnaPath, root_in, rooted, Struct, struct_at
from .._resources.theme import Metrics

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type _Edge = Literal["LEFT", "RIGHT", "TOP", "BOTTOM"]
type _Step = _Split | _Retype | EditorState | Arrangement

# --- [MODELS] ---------------------------------------------------------------------------


class Located(msgspec.Struct, frozen=True, kw_only=True):
    """Window, area, and optional region of one host call, the members `Context.temp_override` takes."""

    window: bpy.types.Window
    area: bpy.types.Area
    region: Option[bpy.types.Region] = NOTHING

    @classmethod
    def current(cls, context: bpy.types.Context) -> Outcome[Self]:
        """Returns context window, area, and region, accumulating absences of the first two."""
        return combined(lambda window, area: cls(window=window, area=area, region=option.of_optional(context.region)), rooted(bpy.types.Window, context), rooted(bpy.types.Area, context))

    @classmethod
    def found(cls, window: bpy.types.Window, pointer: int) -> Option[Self]:
        """Finds the area pointer in the current live window inventory, Nothing while absent."""
        requested = window.as_pointer()
        return option.of_optional(
            next(
                (
                    (live, area)
                    for manager in bpy.data.window_managers
                    for live in manager.windows
                    if live.as_pointer() == requested
                    for area in chain(live.screen.areas, live.global_areas)
                    if area.as_pointer() == pointer
                ),
                None,
            )
        ).starmap(lambda live, area: cls(window=live, area=area))

    def within(self, kind: "rna_enums.RegionTypeItems" = "WINDOW") -> Outcome[Self]:
        """Returns the area located at its first region of a type."""
        return region_in(self.area, kind).map(lambda region: msgspec.structs.replace(self, region=Some(region)))

    @property
    def override(self) -> bpy.types.ContextTempOverride:
        """Context override of window, area, and region when located."""
        return bpy.context.temp_override(window=self.window, area=self.area, region=self.region.to_optional())

    def run(self, operator: Operation, properties: Mapping[str, Setting | Option[Setting]], /, *, context: "rna_enums.OperatorContextItems" = "EXEC_DEFAULT") -> Outcome[None]:
        """Runs operator under the located override."""
        return called(operator, properties, context=context, override=Some(self.override)).map(lambda _: None)


class AreaQuery(msgspec.Struct, frozen=True, kw_only=True):
    """Active space class, `ui_type`, and active space condition."""

    space: type[bpy.types.Space]
    ui_type: Option[str] = NOTHING
    shows: Option[Condition] = NOTHING

    def matches(self, area: bpy.types.Area) -> bool:
        """Returns whether the area's active space is of the class, its `ui_type` matches, and the condition holds over that space."""
        active = area.spaces.active
        return isinstance(active, self.space) and all(area.ui_type == kind for kind in self.ui_type.to_list()) and satisfied(self.shows, bpy.context, Some(active))

    def located(self, windows: Iterable[bpy.types.Window]) -> tuple[Located, ...]:
        """Returns matching areas, largest first, each matched under its own override."""

        def matched(at: Located) -> bool:
            with at.override:
                return self.matches(at.area)

        return tuple(sorted(filter(matched, areas(windows)), key=lambda at: -(at.area.width * at.area.height)))

    def first(self, windows: Iterable[bpy.types.Window]) -> Outcome[Located]:
        """Returns largest matching area, or fault naming editor."""
        return option.of_optional(next(iter(self.located(windows)), None)).to_result_with(
            partial(Fault.of, Reason.ABSENT, "WindowManager.windows", member=self.ui_type.default_value(self.space.__name__))
        )


class EditorState(msgspec.Struct, frozen=True, kw_only=True):
    """RNA values in dependency order under the active space, or under a region of a type."""

    region: "Option[rna_enums.RegionTypeItems]" = NOTHING
    values: tuple[tuple[Descriptor[bpy.types.Property], Value | bytes | Struct], ...] = ()

    @classmethod
    def of(cls, root: type[Struct], values: Mapping[RnaPath, Value | bytes | Struct], region: "Option[rna_enums.RegionTypeItems]" = NOTHING) -> Outcome[Self]:
        """Resolves values in declaration order."""
        return accumulated(Descriptor.resolve(root, path, bpy.types.Property).map(lambda setting: (setting, value)) for path, value in values.items()).map(
            lambda pairs: cls(region=region, values=pairs)
        )

    def applied(self, at: Located) -> Outcome[Option[Self]]:
        """Writes values under the located context in order, rolling back on refusal or absent owner.

        Returns:
            Replaced values, Nothing while the base or an owner is absent.
        """

        def applied(target: Located, base: Option[Native]) -> Outcome[Option[Self]]:
            """Writes and restores with the region or space's own target context."""
            done = list[tuple[Native, Descriptor[bpy.types.Property], Value | Struct]]()

            def stopped(entry: tuple[Descriptor[bpy.types.Property], Value | bytes | Struct]) -> Option[Outcome[None]]:
                setting, value = entry
                owner = base.filter(lambda held: isinstance(held, setting.root)).bind(lambda held: struct_at(held, setting.owner))
                match owner.map(lambda held: (held, setting.write(held, value))):
                    case Some((held, Ok(prior))):
                        done.extend((held, setting, replaced) for replaced in prior.to_list())
                        return NOTHING
                    case missed:
                        return Some(missed.map(lambda pair: pair[1].map(lambda _: None)).default_value(Ok(None)))

            with target.override:
                match seq.try_pick(stopped)(self.values):
                    case Some(failure):
                        return accumulated((failure, *(descriptor.write(held, prior) for held, descriptor, prior in reversed(done)))).map(lambda _: NOTHING)
                    case _:
                        return Ok(Some(msgspec.structs.replace(self, values=tuple((setting, prior) for _, setting, prior in reversed(done)))))

        return self.region.map(
            lambda kind: region_in(at.area, kind).to_option().map(lambda region: applied(msgspec.structs.replace(at, region=Some(region)), Some(region))).default_value(Ok(NOTHING))
        ).default_with(lambda: applied(at, option.of_optional(at.area.spaces.active)))


class NodeEditing(msgspec.Struct, frozen=True, kw_only=True):
    """Node editor cursor, edited tree, and selected active node."""

    cursor: tuple[float, float]
    tree: bpy.types.NodeTree
    active: Option[bpy.types.Node]

    @classmethod
    def of(cls, context: bpy.types.Context) -> Outcome[Self]:
        """Returns the node editor's state, or fault for a context holding no node editor or edited tree."""
        match context.space_data:
            case bpy.types.SpaceNodeEditor(cursor_location=cursor) as space:
                return (
                    option
                    .of_optional(space.edit_tree)
                    .map(lambda tree: cls(cursor=(cursor.x, cursor.y), tree=tree, active=option.of_optional(tree.nodes.active).filter(lambda node: node.select)))
                    .to_result_with(lambda: Fault.of(Reason.ABSENT, space, member="edit_tree"))
                )
            case _:
                return Error(Fault.of(Reason.ABSENT, context, member="SpaceNodeEditor.WINDOW"))


class _Split(msgspec.Struct, frozen=True, kw_only=True):
    """Editor split off at an edge, `share` of the source span inside (0, 0.5), its state applied on the next pass."""

    side: _Edge
    share: float
    ui_type: str
    state: EditorState = EditorState()


class _Retype(msgspec.Struct, frozen=True, kw_only=True):
    """Editor type change, its state applied on the next pass."""

    ui_type: str
    state: EditorState = EditorState()


class Arrangement(msgspec.Struct, frozen=True, kw_only=True):
    """Steps applied to one area one host pass apart, then an optional maximization, holding the writes that revert each."""

    at: Located
    steps: tuple[_Step, ...] = ()
    use_hide_panels: Option[bool] = NOTHING
    undo: tuple[Callable[[], Outcome[None]], ...] = ()

    def advanced(self) -> Outcome[Option[Self]]:
        """Applies the next step on the live area, Nothing once every step and the maximization applied."""
        match self.steps, self.use_hide_panels:
            case (), Nothing():
                return Ok(NOTHING)
            case _:
                pointer = self.at.area.as_pointer()
                return Located.found(self.at.window, pointer).to_result_with(lambda: Fault.of(Reason.ABSENT, self.at.window, member=pointer)).bind(self.stepped)

    def stepped(self, at: Located) -> Outcome[Option[Self]]:
        """Applies the head step, a retype or split leaving its state as the next step and a nested arrangement merging its reverts once done."""
        window = at.window

        def kept(undo: Callable[[], Outcome[None]], *following: _Step) -> Option[Self]:
            return Some(msgspec.structs.replace(self, steps=(*following, *self.steps[1:]), undo=(*self.undo, undo)))

        match self.steps:
            case (EditorState() as state, *_):
                return state.applied(at).map(
                    lambda prior: prior.map(lambda held: kept(partial(_reached, window, at.area.as_pointer(), lambda live: held.applied(live).map(lambda _: None)))).default_value(Some(self))
                )
            case (_Retype(ui_type=ui_type, state=state), *_):
                prior = at.area.ui_type
                return written(at.area, ("ui_type",), ui_type).map(
                    lambda _: kept(partial(_reached, window, at.area.as_pointer(), lambda live: written(live.area, ("ui_type",), prior).map(lambda _: None)), *((state,) if state.values else ()))
                )
            case (_Split(side=side, share=share, ui_type=ui_type, state=state), *_):
                before = frozenset(area.as_pointer() for area in window.screen.areas)
                return (
                    at
                    .run(bpy.ops.screen.area_split, {"direction": "HORIZONTAL" if side in {"TOP", "BOTTOM"} else "VERTICAL", "factor": 1.0 - share if side in {"TOP", "RIGHT"} else share})
                    .bind(
                        lambda _: option.of_optional(next((area for area in window.screen.areas if area.as_pointer() not in before), None)).to_result_with(
                            partial(Fault.of, Reason.ABSENT, window.screen, member="screen.area_split")
                        )
                    )
                    .bind(
                        lambda area: written(area, ("ui_type",), ui_type).map(
                            lambda _: kept(
                                partial(_reached, window, area.as_pointer(), lambda live: live.run(bpy.ops.screen.area_close, {})),
                                *((Arrangement(at=Located(window=window, area=area), steps=(state,)),) if state.values else ()),
                            )
                        )
                    )
                )
            case (Arrangement() as nested, *rest):
                return nested.advanced().bind(
                    lambda moved: moved.map(lambda held: Ok(Some(msgspec.structs.replace(self, steps=(held, *rest))))).default_with(
                        lambda: msgspec.structs.replace(self, steps=tuple(rest), undo=(*self.undo, *nested.undo)).stepped(at)
                    )
                )
            case _:
                return self.use_hide_panels.map(lambda hidden: self._maximized(at, hidden=hidden)).default_value(Ok(NOTHING))

    def _maximized(self, at: Located, *, hidden: bool) -> Outcome[Option[Self]]:
        """Maximizes a tiled editor and reverses that same native toggle."""
        window = at.window

        def maximized(_: None) -> Option[Self]:
            screen = window.screen.session_uid

            def restored() -> Outcome[None]:
                return (
                    called(bpy.ops.screen.screen_full_area, {"use_hide_panels": hidden}, override=Some(bpy.context.temp_override(window=window))).map(lambda _: None)
                    if window.screen.session_uid == screen
                    else Ok(None)
                )

            return Some(msgspec.structs.replace(self, use_hide_panels=NOTHING, undo=(*self.undo, restored)))

        return Error(Fault.of(Reason.UNMET, at.area, member="tiled screen")) if window.screen.show_fullscreen else at.run(bpy.ops.screen.screen_full_area, {"use_hide_panels": hidden}).map(maximized)

    def reverted(self) -> Outcome[None]:
        """Reverts applied steps in reverse order, accumulating refusals."""
        return accumulated(undo() for undo in reversed(self.undo)).map(lambda _: None)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [AREAS]


def areas(windows: Iterable[bpy.types.Window]) -> tuple[Located, ...]:
    """Returns every screen and global area of the windows."""
    return tuple(Located(window=window, area=area) for window in windows for area in chain(window.screen.areas, window.global_areas))


def redrawn() -> Outcome[Option[str]]:
    """Tags screen areas for redraw and leaves the undo history unchanged."""
    seq.iter(lambda where: where.area.tag_redraw())(where for manager in root_in(bpy.types.WindowManager, bpy.context).to_list() for where in areas(manager.windows))
    return Ok(NOTHING)


def region_in(area: bpy.types.Area, kind: "rna_enums.RegionTypeItems" = "WINDOW") -> Outcome[bpy.types.Region]:
    """Returns the area's first region of a type."""
    return option.of_optional(next((region for region in area.regions if region.type == kind), None)).to_result_with(partial(Fault.of, Reason.ABSENT, area, member=kind))


def _reached(window: bpy.types.Window, pointer: int, revert: Callable[[Located], Outcome[None]]) -> Outcome[None]:
    """Reverts the area by session pointer while it exists, Ok once removed."""
    return Located.found(window, pointer).map(revert).default_value(Ok(None))


# --- [REGIONS]


def flipped(located: Located, side: _Edge) -> Outcome[None]:
    """Moves the located region to `side` across its axis."""
    axis = next(axis for axis in (("LEFT", "RIGHT"), ("TOP", "BOTTOM")) if side in axis)

    def moved(region: bpy.types.Region) -> Outcome[None]:
        match region.alignment:
            case aligned if aligned == side:
                return Ok(None)
            case aligned if aligned in axis:
                return located.run(bpy.ops.screen.region_flip, {})
            case aligned:
                return Error(Fault.of(Reason.OUTSIDE, located.area, aligned, member=", ".join(axis)))

    return located.region.to_result_with(partial(Fault.of, Reason.ABSENT, located.area, member="region")).bind(moved)


def quadded(located: Located, *, shown: bool) -> Outcome[None]:
    """Toggles quad view of the located 3D View region when its state differs."""

    def toggled(space: bpy.types.SpaceView3D) -> Outcome[None]:
        return (
            Ok(None)
            if (len(space.region_quadviews) > 0) == shown
            else (located.region.filter(lambda region: region.type == "WINDOW").map(lambda _: Ok(located)).default_with(located.within).bind(lambda at: at.run(bpy.ops.screen.region_quadview, {})))
        )

    return (
        option.of_optional(try_downcast(bpy.types.SpaceView3D, located.area.spaces.active)).to_result_with(partial(Fault.of, Reason.ABSENT, located.area, member=bpy.types.SpaceView3D)).bind(toggled)
    )


# --- [COORDINATES]


def to_view(located: Located, x: float, y: float) -> Option[tuple[float, float]]:
    """Returns editor coordinates of located region pixels, Nothing without a region."""

    def viewed(region: bpy.types.Region) -> tuple[float, float]:
        view_x, view_y = map(float, numpy.asarray(region.view2d.region_to_view(x, y)))
        scale = view_scale(located.area)
        return view_x / scale, view_y / scale

    return located.region.map(viewed)


def view_scale(area: bpy.types.Area) -> float:
    """Returns the editor to View2D scale, the interface scale in a node editor and 1 elsewhere."""
    return Metrics.read().scale if area.type == "NODE_EDITOR" else 1.0


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AreaQuery", "Arrangement", "EditorState", "Located", "NodeEditing", "areas", "flipped", "quadded", "redrawn", "region_in", "to_view", "view_scale"]
