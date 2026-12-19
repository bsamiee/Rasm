"""Editor areas, area references, region redraws, Render Viewer queries, and arrangements."""

from collections.abc import Callable, Iterable, Mapping
from functools import partial
from itertools import chain
from typing import ClassVar, final, Literal, Self, TYPE_CHECKING
from weakref import WeakValueDictionary

import bpy
from expression import Error, NOTHING, Nothing, Ok, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason

from ...commands.native import called, Operation, Setting
from ...data.rna.conditions import Condition, satisfied
from ...data.rna.descriptors import Descriptor, Value, written
from ...data.rna.paths import Native, RnaPath, root_in, rooted, Struct, struct_at
from ..resources.theme import Metrics

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Edge = Literal["LEFT", "RIGHT", "TOP", "BOTTOM"]
type Step = Editor | EditorState | Arrangement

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

        def identified(owner: bpy.types.Window, candidate: bpy.types.Area) -> Option[Self]:
            screen = owner.screen
            key = (screen.session_uid, owner.as_pointer(), candidate.as_pointer())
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

        return option.of_optional(next((live for live in areas(w for w in _windows() if w == window) if live.area == area), None)).bind(lambda live: identified(live.window, live.area))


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
    def resolve(cls, ref: AreaRef, *, ui_type: Option[str] = NOTHING, region_address: int | None = None) -> Option[Self]:
        """Resolves a live area and, when supplied, the exact region in that area."""
        windows = (window for window in _windows() if (window.as_pointer(), window.screen.session_uid) == (ref.window_address, ref.screen_uid))

        def located(at: Located) -> Option[Self]:
            match region_address:
                case None:
                    return Some(cls(window=at.window, area=at.area))
                case address:
                    return option.of_optional(next((region for region in at.area.regions if region.as_pointer() == address), None)).map(
                        lambda region: cls(window=at.window, area=at.area, region=Some(region))
                    )

        return option.of_optional(
            next(
                (
                    at
                    for at in areas(windows)
                    if at.area.as_pointer() == ref.address and at.area.ui_type == ui_type.default_value(at.area.ui_type) and any(space.as_pointer() == ref.space_address for space in at.area.spaces)
                ),
                None,
            )
        ).bind(located)

    @property
    def ref(self) -> Option[AreaRef]:
        """Session-local reference for this live area."""
        return AreaRef.of(self.window, self.area)

    def within(self, kind: "rna_enums.RegionTypeItems" = "WINDOW") -> Outcome[Self]:
        """Keeps the located region of the requested type or finds the first one."""
        return self.region.filter(lambda region: region.type == kind).map(Ok).default_with(lambda: region_in(self.area, kind)).map(lambda region: msgspec.structs.replace(self, region=Some(region)))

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
            with at.within().default_value(at).override:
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

        return self.region.map(lambda kind: at.within(kind).to_option().map(lambda target: write_all(target, target.region)).default_value(Ok(NOTHING))).default_with(
            lambda: write_all(at, option.of_optional(at.area.spaces.active))
        )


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
        match self.target:
            case Nothing():
                msgspec.structs.force_setattr(self, "target", self.at.ref)
            case _:
                pass

    def advanced(self) -> Outcome[Option[Self]]:
        """Applies the next editor change under its live window and editor context."""
        match self.steps, self.use_hide_panels:
            case (), Nothing():
                return Ok(NOTHING)
            case (Arrangement() as child, *following), _:
                return child.advanced().map(lambda moved: Some(msgspec.structs.replace(self, steps=(*moved.to_list(), *following), undo=self.undo if moved.is_some() else (*self.undo, *child.undo))))
            case _:
                return self.target.bind(Located.resolve).to_result_with(lambda: Fault.of(Reason.ABSENT, bpy.types.Area, member=self.target.default_value("arrangement editor"))).bind(self._step)

    def _step(self, at: Located) -> Outcome[Option[Self]]:
        def kept(*steps: Step, undo: tuple[Callable[[], Outcome[None]], ...] = ()) -> Option[Self]:
            return Some(msgspec.structs.replace(self, steps=(*steps, *self.steps[1:]), undo=(*self.undo, *undo)))

        def opened(editor: Editor, added: Located, undo: Callable[[], Outcome[None]]) -> Option[Self]:
            return kept(Arrangement(at=added, steps=(msgspec.structs.replace(editor, placement=None),)), undo=(undo,))

        match self.steps:
            case (EditorState() as state, *_):
                return state.applied(at).map(lambda prior: kept(undo=tuple(partial(reached, self.target, lambda live: held.applied(live).map(lambda _: None)) for held in prior.to_list())))
            case (Editor(placement=(side, share)) as editor, *_):
                return _split(at, side, share).map(lambda added: opened(editor, added, partial(reached, self.target, partial(_join_split, added.ref))))
            case (Editor(placement="WINDOW") as editor, *_):
                return _float(at).map(lambda added: opened(editor, added, partial(reached, added.ref, lambda live: live.run(bpy.ops.wm.window_close, {}))))
            case (Editor(ui_type=kind, state=state, placement=None), *_):
                prior_type = at.area.ui_type

                def restored(live: Located) -> Outcome[None]:
                    return written(live.area, ("ui_type",), prior_type).map(lambda _: None)

                return written(at.area, ("ui_type",), kind).map(lambda prior: kept(*((state,) if state.values else ()), undo=tuple(partial(reached, self.target, restored) for _ in prior.to_list())))
            case _:
                return self.use_hide_panels.map(lambda hidden: self._maximize(at, hidden=hidden)).default_value(Ok(NOTHING))

    def _maximize(self, at: Located, *, hidden: bool) -> Outcome[Option[Self]]:
        def maximized(_: None) -> Option[Self]:
            address, screen = at.window.as_pointer(), at.window.screen.session_uid

            def restored() -> Outcome[None]:
                return accumulated(
                    called(bpy.ops.screen.screen_full_area, {"use_hide_panels": hidden}, override=Some(bpy.context.temp_override(window=window)))
                    for window in _windows()
                    if (window.as_pointer(), window.screen.session_uid) == (address, screen)
                ).map(lambda _: None)

            return Some(msgspec.structs.replace(self, use_hide_panels=NOTHING, undo=(*self.undo, restored)))

        return (
            Error(Fault.of(Reason.UNMET, at.area, member="tiled screen")) if at.window.screen.show_fullscreen else at.run(bpy.ops.screen.screen_full_area, {"use_hide_panels": hidden}).map(maximized)
        )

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


def _windows() -> Iterable[bpy.types.Window]:
    return (window for manager in bpy.data.window_managers for window in manager.windows)


def areas(windows: Iterable[bpy.types.Window]) -> tuple[Located, ...]:
    """Returns every screen and global area of the windows."""
    return tuple(Located(window=window, area=area) for window in windows for area in chain(window.screen.areas, window.global_areas))


def redrawn() -> Outcome[Option[str]]:
    """Tags screen areas for redraw and leaves the undo history unchanged."""
    seq.iter(lambda where: where.area.tag_redraw())(where for manager in root_in(bpy.types.WindowManager, bpy.context).to_list() for where in areas(manager.windows))
    return Ok(NOTHING)


def tag_regions(targets: Iterable[Located], *, region_type: "Option[rna_enums.RegionTypeItems]" = NOTHING, refresh_popup: bool = False) -> None:
    """Tags only regions matching `targets` (and optional `region_type`) via `Region.tag_redraw()`, plus active popup via `tag_refresh_ui()` when requested."""
    seq.iter(lambda region: region.tag_redraw())(
        region
        for at in targets
        for region in at.region.map(lambda held: (held,)).default_with(lambda: tuple(region for region in at.area.regions if region.type == region_type.default_value(region.type)))
    )
    if refresh_popup:
        seq.iter(lambda popup: popup.tag_refresh_ui())(option.of_optional(bpy.context.region_popup).to_list())


def region_in(area: bpy.types.Area, kind: "rna_enums.RegionTypeItems" = "WINDOW") -> Outcome[bpy.types.Region]:
    """Returns the area's first region of a type."""
    return option.of_optional(next((region for region in area.regions if region.type == kind), None)).to_result_with(partial(Fault.of, Reason.ABSENT, area, member=kind))


def reached(ref: Option[AreaRef], revert: Callable[[Located], Outcome[None]]) -> Outcome[None]:
    """Reverts an area while it is live."""
    return ref.bind(Located.resolve).map(revert).default_value(Ok(None))


def _split(at: Located, side: Edge, share: float) -> Outcome[Located]:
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
            .bind(lambda _: source.run(bpy.ops.screen.area_join, {"source_xy": (a.x + a.width // 2, a.y + a.height // 2), "target_xy": (b.x + b.width // 2, b.y + b.height // 2)}))
        )

    return reached(added, join)


def _float(at: Located) -> Outcome[Located]:
    before = frozenset(window.as_pointer() for window in _windows())

    def located(_: None) -> Outcome[Located]:
        added = tuple(window for window in _windows() if window.as_pointer() not in before)
        match added:
            case (window,) if len(window.screen.areas) == 1:
                return Ok(Located(window=window, area=window.screen.areas[0]))
            case _:
                return Error(Fault.of(Reason.ABSENT, bpy.types.Window, member="duplicated editor"))

    return at.run(bpy.ops.screen.area_dupli, {}, context="INVOKE_DEFAULT").bind(located)


# --- [RENDER_VIEWER]


def render_viewer(space: bpy.types.Space | None, /) -> Option[bpy.types.SpaceImageEditor]:
    """Returns the native image editor when Blender uses it as a Render Viewer."""
    match space:
        case bpy.types.SpaceImageEditor(is_render_viewer=True) as editor:
            return Some(editor)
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
    match located.area.spaces.active:
        case bpy.types.SpaceView3D(region_quadviews=views) if bool(len(views)) == shown:
            return Ok(None)
        case bpy.types.SpaceView3D():
            return located.within().bind(lambda at: at.run(bpy.ops.screen.region_quadview, {}))
        case _:
            return Error(Fault.of(Reason.ABSENT, located.area, member=bpy.types.SpaceView3D))


# --- [COORDINATES]


def to_view(located: Located, x: float, y: float) -> Option[tuple[float, float]]:
    """Returns editor coordinates of located region pixels without NumPy wrapping, Nothing without a region."""

    def viewed(region: bpy.types.Region) -> tuple[float, float]:
        coords = region.view2d.region_to_view(x, y)
        scale = view_scale(located.area)
        return coords[0] / scale, coords[1] / scale

    return located.region.map(viewed)


def view_scale(area: bpy.types.Area) -> float:
    """Returns the editor to View2D scale, the interface scale in a node editor and 1 elsewhere."""
    return Metrics.read().scale if area.type == "NODE_EDITOR" else 1.0
