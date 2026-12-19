"""Editor areas, area references, region redraws, Render Viewer queries, and arrangements."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import nullcontext
from functools import partial
from itertools import chain
from typing import ClassVar, final, Literal, Self, TYPE_CHECKING
from weakref import WeakValueDictionary

import bpy
from expression import Error, identity, NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import seq
import msgspec

from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason

from ...commands.native import called, Operation, Setting
from ...data.rna.conditions import Condition, satisfied
from ...data.rna.descriptors import Descriptor, Value, written
from ...data.rna.paths import Native, RnaPath, root_in, rooted, Struct, struct_at
from ...errors import attempt
from ...nodes.trees import group_tree
from ..resources.theme import Metrics

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Edge = Literal["LEFT", "RIGHT", "TOP", "BOTTOM"]
type Step = Editor | EditorState | Arrangement

# --- [CONSTANTS] ------------------------------------------------------------------------

_FINISHED: frozenset["rna_enums.OperatorReturnItems"] = frozenset({"FINISHED"})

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
    def of(cls, window: bpy.types.Window, area: bpy.types.Area, /) -> "Option[AreaRef]":
        """Captures identity from the owning window's live area collection."""
        live = next((at.area for at in _locations(owner for owner in _windows() if owner == window) if at.area == area), None)
        if live is None or (active := live.spaces.active) is None:
            return NOTHING
        address, screen = _window_screen(window)
        key = (address, screen, live.as_pointer())
        prior = cls._live.get(key)
        if prior is not None and _contains_space(live, prior.space_address):
            return Some(prior)
        ref = cls(window_address=address, screen_uid=screen, address=key[2], space_address=active.as_pointer())
        cls._live[key] = ref
        return Some(ref)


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
        windows = (window for window in _windows() if _window_screen(window) == (ref.window_address, ref.screen_uid))
        candidates = (
            (at.window, area)
            for at in _locations(windows)
            for area in (at.area,)
            if area.as_pointer() == ref.address and area.ui_type == ui_type.default_value(area.ui_type) and _contains_space(area, ref.space_address)
        )
        match next(candidates, None), region_address:
            case (window, area), None:
                return Some(cls(window=window, area=area))
            case (window, area), address:
                return next((Some(cls(window=window, area=area, region=Some(region))) for region in area.regions if region.as_pointer() == address), NOTHING)
            case _:
                return NOTHING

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

    def run(
        self,
        operator: Operation | str,
        properties: Mapping[str, Setting | set[str] | Option[Setting]] | None = None,
        /,
        *,
        context: "rna_enums.OperatorContextItems" = "EXEC_DEFAULT",
        undo: bool = False,
        accept: frozenset["rna_enums.OperatorReturnItems"] | None = None,
    ) -> Outcome[None]:
        """Runs an operator in the located context with the requested native status policy."""
        invoke = called if accept is None else partial(called, accept=accept)
        return invoke(operator, properties or {}, context=context, undo=undo, override=Some(self.override)).map(lambda _: None)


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
        return tuple(sorted(self._matching(windows), key=_area_size, reverse=True))

    def first(self, windows: Iterable[bpy.types.Window]) -> Outcome[Located]:
        """Returns largest matching area, or fault naming editor."""
        return option.of_optional(max(self._matching(windows), key=_area_size, default=None)).to_result_with(
            partial(Fault.of, Reason.ABSENT, "WindowManager.windows", member=self.ui_type.default_value(self.space.__name__))
        )

    def _matching(self, windows: Iterable[bpy.types.Window]) -> Iterable[Located]:
        def matched(at: Located) -> bool:
            with at.within().default_value(at).override if self.shows.is_some() else nullcontext():
                return self.matches(at.area)

        return filter(matched, _locations(windows))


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
        match self.region:
            case Some(kind):
                return at.within(kind).to_option().map(lambda target: self._write(target, target.region)).default_value(Ok(NOTHING))
            case _:
                return self._write(at, option.of_optional(at.area.spaces.active))

    def _write(self, at: Located, base: Option[Native]) -> Outcome[Option[Self]]:
        changes = list[tuple[Native, Descriptor[bpy.types.Property], Value | Struct]]()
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


class NodeEditing(msgspec.Struct, frozen=True, kw_only=True):
    """The live node canvas and its current tree, cursor, and selected active node."""

    target: AreaRef
    space_address: int
    region_address: int
    depth: int
    cursor: tuple[float, float]
    tree: bpy.types.NodeTree
    active: Option[bpy.types.Node]

    @classmethod
    def of(cls, context: bpy.types.Context) -> Outcome[Self]:
        """Captures the invoking node editor and its main region from any of its regions."""
        return Located.current(context).bind(Located.within).bind(cls._capture)

    @classmethod
    def open(cls, at: Located, tree: bpy.types.NodeTree, /) -> Outcome[Self]:
        """Opens a pinned tree root in the supplied area using its native editor type."""

        def shown(canvas: Located) -> Outcome[Self]:
            match canvas.area.spaces.active:
                case bpy.types.SpaceNodeEditor() as space:
                    with canvas.override:
                        space.pin = True
                        match space.node_tree:
                            case root if root == tree and len(space.path):
                                seq.iter(lambda _: space.path.pop())(range(len(space.path) - 1))
                            case _:
                                space.path.start(tree)
                    return cls._capture(canvas)
                case _:
                    return Error(Fault.of(Reason.ABSENT, canvas.area, member=bpy.types.SpaceNodeEditor))

        area = msgspec.structs.replace(at, region=NOTHING)
        return attempt(tree, lambda: _retyped(tree.bl_idname, area).bind(lambda _: area.within()).bind(shown)).bind(identity)

    def navigate(self, *groups: bpy.types.Node, depth: int | None = None) -> Outcome[Self]:
        """Keeps the native path through `depth` crumbs, then enters the specified group instances in order."""

        def moved(at: Located, space: bpy.types.SpaceNodeEditor) -> Outcome[Self]:
            path = space.path
            retained = len(path) if depth is None else depth
            match retained:
                case index if 1 <= index <= len(path):
                    root = path[index - 1].node_tree
                case _:
                    return Error(Fault.of(Reason.OUTSIDE, self.tree, retained, member=bpy.types.NodeTreePath))
            children = tuple(map(group_tree, groups))

            def followed(children: tuple[bpy.types.NodeTree, ...]) -> Outcome[Self]:
                seq.iter(lambda _: path.pop())(range(len(path) - retained))
                seq.iter(lambda pair: path.append(pair[1], node=pair[0]))(zip(groups, children, strict=True))
                return self._capture(at)

            return accumulated(
                parent.filter(lambda tree: group.id_data == tree).bind(lambda _: child).to_result_with(partial(Fault.of, Reason.UNMET, group, member=bpy.types.NodeTreePath))
                for group, parent, child in zip(groups, (option.of_optional(root), *children), children)
            ).bind(followed)

        return self._in_editor(moved)

    def frame(self, *, selected: bool = False) -> Outcome[None]:
        """Frames all or selected nodes after the native canvas has drawn them."""
        operator = bpy.ops.node.view_selected if selected else bpy.ops.node.view_all
        return self._in_editor(lambda at, _: at.run(operator, accept=_FINISHED))

    def edit[T](self, apply: Callable[[Self], Outcome[T]], /) -> Outcome[T]:
        """Applies a graph edit under the live canvas context with its current cursor and selection."""
        return self._in_editor(lambda at, _: self._capture(at).bind(apply))

    @classmethod
    def _capture(cls, at: Located) -> Outcome[Self]:
        match at.area.spaces.active, at.region:
            case bpy.types.SpaceNodeEditor(edit_tree=bpy.types.NodeTree() as tree, cursor_location=cursor) as space, Some(region):
                return at.ref.map(
                    lambda target: cls(
                        target=target,
                        space_address=space.as_pointer(),
                        region_address=region.as_pointer(),
                        depth=len(space.path),
                        cursor=(cursor.x, cursor.y),
                        tree=tree,
                        active=option.of_optional(tree.nodes.active).filter(lambda node: node.select),
                    )
                ).to_result_with(partial(Fault.of, Reason.ABSENT, at.area, member=AreaRef))
            case bpy.types.SpaceNodeEditor() as space, _:
                return Error(Fault.of(Reason.ABSENT, space, member=bpy.types.NodeTree))
            case _:
                return Error(Fault.of(Reason.ABSENT, at.area, member=bpy.types.SpaceNodeEditor))

    def _in_editor[T](self, apply: Callable[[Located, bpy.types.SpaceNodeEditor], Outcome[T]], /) -> Outcome[T]:
        def invoked(at: Located) -> Outcome[T]:
            match at.area.spaces.active:
                case bpy.types.SpaceNodeEditor(edit_tree=tree) as space if space.as_pointer() == self.space_address and tree == self.tree:
                    with at.override:
                        return apply(at, space)
                case _:
                    return Error(Fault.of(Reason.ABSENT, at.area, member=bpy.types.SpaceNodeEditor))

        return Located.resolve(self.target, region_address=self.region_address).to_result_with(partial(Fault.of, Reason.ABSENT, self.target, member=bpy.types.Region)).bind(invoked)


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
                return _retyped(editor.ui_type, at).map(
                    lambda prior: self._continued(*((editor.state,) if editor.state.values else ()), undo=tuple(partial(reached, self.target, partial(_retyped, prior_type)) for _ in prior.to_list()))
                )
            case bool(hidden):
                return self._maximize(at, hidden=hidden)

    def _placed(self, editor: Editor, source: Located, added: Located) -> Option[Self]:
        child = Arrangement(at=added, steps=(msgspec.structs.replace(editor, placement=None),))
        undo = (
            partial(reached, self.target, partial(_join_split, child.target)) if added.window == source.window else partial(_restore_window, _window_screen(added.window), bpy.ops.wm.window_close, {})
        )
        return self._continued(child, undo=(undo,))

    def _maximize(self, at: Located, *, hidden: bool) -> Outcome[Option[Self]]:
        if at.window.screen.show_fullscreen:
            return Error(Fault.of(Reason.UNMET, at.area, member="tiled screen"))
        properties = {"use_hide_panels": hidden}
        operator = bpy.ops.screen.screen_full_area

        def maximized(_: None) -> Option[Self]:
            restore = partial(_restore_window, _window_screen(at.window), operator, properties)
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


def _windows() -> Iterable[bpy.types.Window]:
    return (window for manager in bpy.data.window_managers for window in manager.windows)


def _window_screen(window: bpy.types.Window) -> tuple[int, int]:
    return window.as_pointer(), window.screen.session_uid


def _contains_space(area: bpy.types.Area, address: int) -> bool:
    return any(space.as_pointer() == address for space in area.spaces)


def _locations(windows: Iterable[bpy.types.Window]) -> Iterable[Located]:
    return (Located(window=window, area=area) for window in windows for area in chain(window.screen.areas, window.global_areas))


def _area_size(at: Located) -> int:
    return at.area.width * at.area.height


def areas(windows: Iterable[bpy.types.Window]) -> tuple[Located, ...]:
    """Returns every screen and global area of the windows."""
    return tuple(_locations(windows))


def redrawn() -> Outcome[Option[str]]:
    """Tags screen areas for redraw and leaves the undo history unchanged."""
    seq.iter(lambda where: where.area.tag_redraw())(where for manager in root_in(bpy.types.WindowManager, bpy.context).to_list() for where in areas(manager.windows))
    return Ok(NOTHING)


def tag_regions(targets: Iterable[Located], *, region_type: "Option[rna_enums.RegionTypeItems]" = NOTHING, refresh_popup: bool = False) -> None:
    """Tags only regions matching `targets` (and optional `region_type`) via `Region.tag_redraw()`, plus active popup via `tag_refresh_ui()` when requested."""
    seq.iter(lambda region: region.tag_redraw())(
        region for at in targets for region in at.region.map(lambda held: (held,)).default_with(lambda: at.area.regions) if region.type == region_type.default_value(region.type)
    )
    if refresh_popup:
        seq.iter(lambda popup: popup.tag_refresh_ui())(option.of_optional(bpy.context.region_popup).to_list())


def region_in(area: bpy.types.Area, kind: "rna_enums.RegionTypeItems" = "WINDOW") -> Outcome[bpy.types.Region]:
    """Returns the area's first region of a type."""
    return option.of_optional(next((region for region in area.regions if region.type == kind), None)).to_result_with(partial(Fault.of, Reason.ABSENT, area, member=kind))


def reached[T](ref: Option[AreaRef], revert: Callable[[Located], Outcome[T]]) -> Outcome[None]:
    """Reverts an area while it is live."""
    return ref.bind(Located.resolve).map(lambda at: revert(at).map(lambda _: None)).default_value(Ok(None))


def _retyped(kind: str, at: Located) -> Outcome[Option[Value | Struct]]:
    with at.override:
        return written(at.area, ("ui_type",), kind)


def _restore_window(owner: tuple[int, int], operator: Operation, properties: Mapping[str, Setting]) -> Outcome[None]:
    return next(
        (Located(window=window, area=area).run(operator, properties, accept=_FINISHED) for window in _windows() if _window_screen(window) == owner for area in window.screen.areas[:1]), Ok(None)
    )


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
    before = frozenset(window.as_pointer() for window in _windows())

    def located(_: None) -> Outcome[Located]:
        added = tuple(window for window in _windows() if window.as_pointer() not in before)
        match added:
            case (window,) if len(window.screen.areas) == 1:
                return Ok(Located(window=window, area=window.screen.areas[0]))
            case _:
                return Error(Fault.of(Reason.ABSENT, bpy.types.Window, member="duplicated editor"))

    return at.run(bpy.ops.screen.area_dupli, context="INVOKE_DEFAULT", accept=_FINISHED).bind(located)


# --- [RENDER_VIEWER]


def render_viewer(space: bpy.types.Space | None, /) -> Option[bpy.types.SpaceImageEditor]:
    """Returns the native image editor when Blender uses it as a Render Viewer."""
    return option.of_optional(try_downcast(bpy.types.SpaceImageEditor, space)).filter(lambda editor: editor.is_render_viewer)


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
