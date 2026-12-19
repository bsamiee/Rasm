"""Editor areas, area references, region redraws, Render Viewer queries, and arrangements."""

from collections.abc import Callable, Iterable, Mapping
from functools import partial
from itertools import chain
from typing import ClassVar, final, Literal, Self, TYPE_CHECKING
from weakref import WeakValueDictionary

import bpy
from expression import Error, NOTHING, Nothing, Ok, Option, option, Some, try_downcast
from expression.collections import seq
import msgspec

from rasm.records.faults import accumulated, combined, Fault, Outcome, paired, Reason

from ...commands.native import called, Operation, Setting
from ...data.rna.conditions import Condition, satisfied
from ...data.rna.descriptors import Descriptor, Value, written
from ...data.rna.paths import Native, RnaPath, root_in, rooted, Struct, struct_at
from ..resources.theme import Metrics

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Edge = Literal["LEFT", "RIGHT", "TOP", "BOTTOM"]
type Step = SplitStep | RetypeStep | EditorState | Arrangement

# --- [MODELS] ---------------------------------------------------------------------------


@final
class AreaRef(msgspec.Struct, frozen=True, kw_only=True, weakref=True):
    """Session-local identity of an area and a space retained by its editor history."""

    screen_uid: int
    window_address: int
    address: int
    space_address: int
    _live: ClassVar[WeakValueDictionary[tuple[int, int, int], "AreaRef"]] = WeakValueDictionary()

    @classmethod
    def of(cls, window: bpy.types.Window, area: bpy.types.Area, /) -> Option[Self]:
        """Captures identity from the owning window's live area collection."""
        screen = window.screen

        def identified(candidate: bpy.types.Area) -> Option[Self]:
            key = (screen.session_uid, window.as_pointer(), candidate.as_pointer())
            spaces = tuple(space.as_pointer() for space in candidate.spaces)
            match cls._live.get(key), spaces:
                case cls(space_address=held) as prior, _ if held in spaces:
                    return Some(prior)
                case _, (active, *_):
                    discovered = cls(screen_uid=key[0], window_address=key[1], address=key[2], space_address=active)
                    cls._live[key] = discovered
                    return Some(discovered)
                case _:
                    return NOTHING

        return option.of_optional(next((candidate for candidate in chain(screen.areas, window.global_areas) if candidate == area), None)).bind(identified)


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
    def resolve(cls, ref: AreaRef, *, ui_type: Option[str] = NOTHING) -> Option[Self]:
        """Resolves identity against live areas and their retained spaces."""
        expected = ui_type.to_optional()
        return option.of_optional(
            next(
                (
                    cls(window=window, area=area)
                    for manager in bpy.data.window_managers
                    for window in manager.windows
                    if window.as_pointer() == ref.window_address and window.screen.session_uid == ref.screen_uid
                    for area in chain(window.screen.areas, window.global_areas)
                    if area.as_pointer() == ref.address and any(space.as_pointer() == ref.space_address for space in area.spaces)
                    if expected is None or area.ui_type == expected
                ),
                None,
            )
        )

    @property
    def ref(self) -> Option[AreaRef]:
        """Session-local reference for this live area."""
        return AreaRef.of(self.window, self.area)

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


class RenderViewerState(msgspec.Struct, frozen=True, kw_only=True):
    """Blender 5.4 Render Viewer query snapshot read from a `SpaceImageEditor`."""

    is_render_viewer: bool
    has_render_stages: bool
    render_stage: "rna_enums.SpaceImageRenderStageItems"
    render_display_compositor: Literal["OUTPUT", "ACTIVE_VIEWER"]
    render_slot: str
    render_scene: bpy.types.Scene | None
    image: bpy.types.Image | None

    @classmethod
    def of(cls, space: bpy.types.SpaceImageEditor, /) -> Self:
        """Reads 5.4 Render Viewer state from an image editor space."""
        return cls(
            is_render_viewer=space.is_render_viewer,
            has_render_stages=space.has_render_stages,
            render_stage=space.render_stage,
            render_display_compositor=space.render_display_compositor,
            render_slot=space.render_slot,
            render_scene=space.render_scene,
            image=space.image,
        )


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
        """Writes values under the located context in order, rolling back on refusal or absent owner."""

        def write_all(target: Located, base: Option[Native]) -> Outcome[Option[Self]]:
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
            lambda kind: region_in(at.area, kind).to_option().map(lambda region: write_all(msgspec.structs.replace(at, region=Some(region)), Some(region))).default_value(Ok(NOTHING))
        ).default_with(lambda: write_all(at, option.of_optional(at.area.spaces.active)))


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


class SplitStep(msgspec.Struct, frozen=True, kw_only=True):
    """Editor split off at an edge, `share` of the source span inside (0, 0.5), its state applied on the next pass."""

    side: Edge
    share: float
    ui_type: str
    state: EditorState = EditorState()


class RetypeStep(msgspec.Struct, frozen=True, kw_only=True):
    """Editor type change, its state applied on the next pass."""

    ui_type: str
    state: EditorState = EditorState()


class Arrangement(msgspec.Struct, frozen=True, kw_only=True):
    """Editor changes applied one host pass apart with reversals in acquisition order."""

    at: Located
    target: Option[AreaRef] = NOTHING
    steps: tuple[Step, ...] = ()
    use_hide_panels: Option[bool] = NOTHING
    undo: tuple[Callable[[], Outcome[None]], ...] = ()

    def advanced(self) -> Outcome[Option[Self]]:
        """Applies the next step, reversing previous changes when a step fails."""
        return _advance(self).or_else_with(lambda faults: paired(Error(faults), self.reverted()).map(lambda _: NOTHING))

    def stepped(self, at: Located) -> Outcome[Option[Self]]:
        """Applies the head step, a retype or split leaving its state as the next step and a nested arrangement merging its reverts once done."""
        current_ref = self.target.or_else_with(lambda: at.ref)

        def kept(*following: Step, undo: tuple[Callable[[], Outcome[None]], ...] = ()) -> Option[Self]:
            return Some(msgspec.structs.replace(self, steps=(*following, *self.steps[1:]), undo=(*self.undo, *undo)))

        match self.steps:
            case (EditorState() as state, *_):
                return state.applied(at).map(lambda prior: kept(undo=tuple(partial(reached, current_ref, lambda live: held.applied(live).map(lambda _: None)) for held in prior.to_list())))
            case (RetypeStep(ui_type=ui_type, state=state), *_):
                prior = at.area.ui_type
                return written(at.area, ("ui_type",), ui_type).map(
                    lambda _: kept(*((state,) if state.values else ()), undo=(partial(reached, current_ref, lambda live: written(live.area, ("ui_type",), prior).map(lambda _: None)),))
                )
            case (SplitStep(side=side, share=share, ui_type=ui_type, state=state), *_):
                return split(at, side, share).map(
                    lambda added: kept(
                        Arrangement(at=added, target=added.ref, steps=(RetypeStep(ui_type=ui_type, state=state),)), undo=(partial(reached, current_ref, partial(join_split, added.ref)),)
                    )
                )
            case (Arrangement() as nested, *_):
                return _advance(nested).map(lambda moved: moved.map(kept).default_with(lambda: kept(undo=nested.undo)))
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
        nested = tuple(step for step in self.steps[:1] if isinstance(step, Arrangement))
        return accumulated((*map(Arrangement.reverted, nested), *(undo() for undo in reversed(self.undo)))).map(lambda _: None)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [AREAS]


def _advance[A: Arrangement](arrangement: A) -> Outcome[Option[A]]:
    match arrangement.steps, arrangement.use_hide_panels:
        case (), Nothing():
            return Ok(NOTHING)
        case _:
            ref = arrangement.target.or_else_with(lambda: arrangement.at.ref)
            return (
                ref
                .bind(Located.resolve)
                .to_result_with(lambda: Fault.of(Reason.ABSENT, "WindowManager.windows", member=ref.default_value("area")))
                .bind(lambda live: msgspec.structs.replace(arrangement, at=live, target=ref).stepped(live))
            )


def areas(windows: Iterable[bpy.types.Window]) -> tuple[Located, ...]:
    """Returns every screen and global area of the windows."""
    return tuple(Located(window=window, area=area) for window in windows for area in chain(window.screen.areas, window.global_areas))


def redrawn() -> Outcome[Option[str]]:
    """Tags screen areas for redraw and leaves the undo history unchanged."""
    seq.iter(lambda where: where.area.tag_redraw())(where for manager in root_in(bpy.types.WindowManager, bpy.context).to_list() for where in areas(manager.windows))
    return Ok(NOTHING)


def tag_regions(targets: Iterable[Located], *, region_type: "Option[rna_enums.RegionTypeItems]" = NOTHING, refresh_popup: bool = False) -> None:
    """Tags only regions matching `targets` (and optional `region_type`) via `Region.tag_redraw()`, plus active popup via `tag_refresh_ui()` when requested."""

    def tag_one(where: Located) -> None:
        match where.region, region_type:
            case Some(region), _:
                region.tag_redraw()
            case Nothing(), Some(kind):
                seq.iter(lambda region: region.tag_redraw())(region for region in where.area.regions if region.type == kind)
            case Nothing(), Nothing():
                seq.iter(lambda region: region.tag_redraw())(where.area.regions)

    seq.iter(tag_one)(targets)
    if refresh_popup:
        seq.iter(lambda popup: popup.tag_refresh_ui())(option.of_optional(bpy.context.region_popup).to_list())


def region_in(area: bpy.types.Area, kind: "rna_enums.RegionTypeItems" = "WINDOW") -> Outcome[bpy.types.Region]:
    """Returns the area's first region of a type."""
    return option.of_optional(next((region for region in area.regions if region.type == kind), None)).to_result_with(partial(Fault.of, Reason.ABSENT, area, member=kind))


def reached(ref: Option[AreaRef], revert: Callable[[Located], Outcome[None]]) -> Outcome[None]:
    """Reverts an area while it is live."""
    return ref.bind(Located.resolve).map(revert).default_value(Ok(None))


def split(at: Located, side: Edge, share: float) -> Outcome[Located]:
    """Splits a smaller editor off the requested edge and resolves the new area."""
    screen = at.window.screen
    before = frozenset(area.as_pointer() for area in screen.areas)
    return (
        Ok(share)
        .filter(lambda value: 0.0 < value < 0.5 and at.area.as_pointer() in before, Fault.of(Reason.OUTSIDE, at.area, share, member="tiled area split share"))
        .bind(
            lambda fraction: at.run(
                bpy.ops.screen.area_split, {"direction": "HORIZONTAL" if side in {"TOP", "BOTTOM"} else "VERTICAL", "factor": 1.0 - fraction if side in {"TOP", "RIGHT"} else fraction}
            )
        )
        .bind(
            lambda _: option.of_optional(next((area for area in screen.areas if area.as_pointer() not in before), None)).to_result_with(
                partial(Fault.of, Reason.ABSENT, screen, member="screen.area_split")
            )
        )
        .map(lambda area: Located(window=at.window, area=area))
    )


def join_split(added: Option[AreaRef], source: Located) -> Outcome[None]:
    """Joins back only a split that still shares a complete edge with its source."""

    def join(other: Located) -> Outcome[None]:
        a, b = source.area, other.area
        metrics = Metrics.read()
        gap = 2 * int(max(metrics.preferences.view.border_width, 1) * metrics.scale) - 1
        adjacent = any(
            at == other_at and size == other_size and max(across, other_across) - min(across + span, other_across + other_span) == gap
            for at, other_at, size, other_size, across, other_across, span, other_span in (
                (a.x, b.x, a.width, b.width, a.y, b.y, a.height, b.height),
                (a.y, b.y, a.height, b.height, a.x, b.x, a.width, b.width),
            )
        )
        return (
            Ok(adjacent)
            .filter(bool, Fault.of(Reason.UNMET, a, b, member="shared split edge"))
            .bind(lambda _: source.run(bpy.ops.screen.area_join, {"source_xy": (a.x + a.width // 2, a.y + a.height // 2), "target_xy": (b.x + b.width // 2, b.y + b.height // 2)}))
        )

    return reached(added, join)


# --- [RENDER_VIEWER]


def render_viewer(space: bpy.types.Space | None, /) -> Option[RenderViewerState]:
    """Returns Blender 5.4 Render Viewer state when `space` is a `SpaceImageEditor` acting as a Render Viewer."""
    match space:
        case bpy.types.SpaceImageEditor(is_render_viewer=True) as editor:
            return Some(RenderViewerState.of(editor))
        case _:
            return NOTHING


def render_viewer_image(scene: bpy.types.Scene, space: bpy.types.SpaceImageEditor, /) -> Option[bpy.types.Image]:
    """Returns the native editor image when its render viewer belongs to the requested scene."""
    return option.of_optional(space.image) if not space.is_render_viewer or space.render_scene == scene else NOTHING


def editor_image(context: bpy.types.Context, /) -> Option[bpy.types.Image]:
    """Returns the image Blender displays for this editor and its selected render stage."""
    return root_in(bpy.types.SpaceImageEditor, context).bind(lambda space: option.of_optional(space.image))


# --- [REGIONS]


def flipped(located: Located, side: Edge) -> Outcome[None]:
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
    """Returns editor coordinates of located region pixels without NumPy wrapping, Nothing without a region."""

    def viewed(region: bpy.types.Region) -> tuple[float, float]:
        coords: object = region.view2d.region_to_view(x, y)
        match coords:
            case float(view_x), float(view_y):
                scale = view_scale(located.area)
                return view_x / scale, view_y / scale
            case _:
                raise TypeError(coords)

    return located.region.map(viewed)


def view_scale(area: bpy.types.Area) -> float:
    """Returns the editor to View2D scale, the interface scale in a node editor and 1 elsewhere."""
    return Metrics.read().scale if area.type == "NODE_EDITOR" else 1.0


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "AreaQuery",
    "AreaRef",
    "Arrangement",
    "Edge",
    "EditorState",
    "Located",
    "NodeEditing",
    "RenderViewerState",
    "RetypeStep",
    "SplitStep",
    "Step",
    "areas",
    "editor_image",
    "flipped",
    "quadded",
    "redrawn",
    "region_in",
    "render_viewer",
    "render_viewer_image",
    "tag_regions",
    "to_view",
    "view_scale",
]
