"""Declare gizmos over an extension's settings, Blender's operators and computed values."""

from collections.abc import Callable, Generator, Iterable, Mapping, Sequence
from contextlib import contextmanager
from dataclasses import dataclass
from functools import cache, partial
from itertools import batched, pairwise, starmap
from types import MappingProxyType
from typing import final, Literal, override, TYPE_CHECKING, TypeIs

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import mathutils
from mathutils.geometry import intersect_point_line_segment, intersect_point_tri_2d
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.keymaps import Location, nesting
from rasm.addons.operators.calls import OperatorCall, ResolvedCall
from rasm.addons.operators.gestures import Press, Travel
from rasm.addons.registration.classes import Interface
from rasm.addons.registration.declarations import Declaration, Declarations, declared_by
from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.operators import OperatorFunction, OperatorValue
from rasm.datablocks.rna.conditions import Condition
from rasm.datablocks.rna.structs import rna_definition
from rasm.datablocks.rna.values import assign
from rasm.editors.icons import Icon, icon_declarations
from rasm.editors.interface.data_paths import DataPath, Finder
from rasm.editors.interface.items import Keyed, LayoutIcon
from rasm.editors.theme import display_color, Metrics, Shade, Theme
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.names import label

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

_NATIVE_TARGETS: Mapping[str, tuple[str, float | tuple[float, ...]]] = MappingProxyType({
    "GIZMO_GT_arrow_3d": ("offset", 0.0),
    "GIZMO_GT_dial_3d": ("offset", 0.0),
    "GIZMO_GT_move_3d": ("offset", (0.0,) * 3),
    **dict.fromkeys(("GIZMO_GT_cage_2d", "GIZMO_GT_cage_3d"), ("matrix", tuple(value for row in mathutils.Matrix.Identity(4) for value in row))),
})

# --- [TYPES] ----------------------------------------------------------------------------

type Target[S] = DataPath | TargetHandler[S, float] | TargetHandler[S, tuple[float, ...]]
type TargetSync[S] = Callable[[Option[S]], Outcome[None]]


# --- [TARGETS]


@final
class TargetHandler[S, V: (float, tuple[float, ...])](msgspec.Struct, frozen=True, kw_only=True):
    """Value a gizmo edits through functions of the group's state, a float or a tuple as the gizmo's target holds.

    A drag keeps the state it began with. `fallback` stands in while the group has no state.
    """

    get: Callable[[S], V]
    set: Callable[[S, V], Outcome[None]]
    range: Callable[[S], tuple[float, float]] | None = None
    fallback: V | None = None

    def synced(self, gizmo: bpy.types.Gizmo, name: str, fallback: float | tuple[float, ...], addon: Addon, /) -> TargetSync[S]:
        """Binds the handler to a gizmo, returning what shows a new state."""
        state: Option[tuple[S, V]] = NOTHING
        value = fallback
        current = False

        def moved(changed: float | tuple[float, ...]) -> None:
            nonlocal value, current
            value, current = changed, False

            def written(held: S, before: V) -> Outcome[None]:
                return self.set(held, changed) if _like(changed, before) else Error(Fault.of(Reason.OUTSIDE, name, changed, member=type(before)))

            addon.log.faults(state.starmap(written).default_value(Ok(None)))

        def extent() -> tuple[float, float]:
            limits = self.range
            return (0.0, 0.0) if limits is None else state.starmap(lambda held, _: limits(held)).default_value((0.0, 0.0))

        def sync(held: Option[S]) -> Outcome[None]:
            nonlocal state, value, current
            state = held.map(lambda holder: (holder, self.get(holder)))
            match state:
                case Some((_, read)):
                    shown: float | tuple[float, ...] = read
                case _:
                    shown = fallback
            if current and value == shown:
                return Ok(None)
            value = shown
            bound = bpy_call(name, gizmo.target_set_handler, name, get=lambda: value, set=moved, range=None if self.range is None else extent)
            current = bound.is_ok()
            return bound

        return sync


# --- [SHAPES]


class Drag(msgspec.Struct, frozen=True, kw_only=True):
    """Edit of what a drag began on. `move` follows the pointer and `cancel` puts it back."""

    move: Callable[[Travel], Outcome[None]]
    cancel: Callable[[], Outcome[None]]


class GizmoShape(Keyed, frozen=True, kw_only=True):
    """Gizmo drawn and picked by its own vertices, with named targets by length or a drag it handles itself."""

    primitive: Literal["POINTS", "LINES", "TRIS", "LINE_STRIP"]
    vertices: tuple[tuple[float, ...], ...]
    targets: Mapping[str, int] = MappingProxyType({})
    drag: Callable[[Addon, bpy.types.Gizmo, bpy.types.Context], Outcome[Option[Drag]]] | None = None

    def _picked(self, matrix: mathutils.Matrix, point: mathutils.Vector, margin: float, /) -> bool:
        points = ((matrix @ mathutils.Vector(vertex).to_3d()).to_2d() for vertex in self.vertices)
        match self.primitive:
            case "POINTS":
                return any((point - vertex).length_squared <= margin * margin for vertex in points)
            case "TRIS":
                return any(intersect_point_tri_2d(point, a, b, c) for a, b, c in batched(points, 3, strict=True))
            case "LINES" | "LINE_STRIP" as primitive:
                edges = batched(points, 2, strict=True) if primitive == "LINES" else pairwise(points)
                return any(intersect_point_line_segment(point, a, b)[1] <= margin for a, b in edges)

    def declarations(self, addon: Addon, /) -> Declarations:
        """Acquires the gizmo class."""
        batch = cache(partial(bpy.types.Gizmo.new_custom_shape, self.primitive, self.vertices))
        shape, reports = self, addon.log

        class Shaped(bpy.types.Gizmo):
            bl_idname = addon.name(bpy.types.Gizmo, shape.key)
            bl_target_properties = tuple({"id": target, "type": "FLOAT", "array_length": length} for target, length in shape.targets.items())

            @override
            def draw(self, context: bpy.types.Context) -> None:
                self.draw_custom_shape(batch())

            @override
            def draw_select(self, context: bpy.types.Context, select_id: int | None = 0) -> None:
                self.draw_custom_shape(batch(), select_id=select_id)

            @override
            def test_select(self, context: bpy.types.Context, location: Sequence[int] | None) -> int:
                metrics = Metrics.read(context)
                margin = max(metrics.line(self.line_width) / 2, metrics.margin / 2)
                return 0 if location is not None and shape._picked(self.matrix_world, mathutils.Vector(location), margin) else -1

        if self.drag is None:
            return (Shaped,)
        start = partial(self.drag, addon)

        class Dragged(Shaped):
            __slots__ = ("gesture",)

            gesture: tuple[Drag, Press, frozenset[Literal["PRECISE", "SNAP"]]] | None

            @override
            def setup(self) -> None:
                self.gesture = None

            @override
            def invoke(self, context: bpy.types.Context, event: bpy.types.Event) -> set["rna_enums.OperatorReturnItems"]:
                match reports.to_option(start(self, context)).bind(lambda ready: ready):
                    case Some(drag):
                        self.gesture = drag, Press.at(event), frozenset()
                        status = self.modal(context, event, None)
                        if "CANCELLED" in status:
                            self.exit(context, cancel=True)
                        return status
                    case _:
                        return {"CANCELLED"}

            @override
            def modal(self, context: bpy.types.Context, event: bpy.types.Event, tweak: set[Literal["PRECISE", "SNAP"]] | None) -> set["rna_enums.OperatorReturnItems"]:
                tweaks = frozenset(tweak or ())
                match self.gesture:
                    case (drag, press, prior) if event.type in {"MOUSEMOVE", "INBETWEEN_MOUSEMOVE"} or event.value == "CLICK_DRAG" or prior != tweaks:
                        self.gesture = drag, press, tweaks
                        result = drag.move(press.travel(event, snapped="SNAP" in tweaks, precise="PRECISE" in tweaks))
                        if (region := context.region) is not None:
                            region.tag_redraw()
                        return {"RUNNING_MODAL"} if reports.to_option(result).is_some() else {"CANCELLED"}
                    case _:
                        return {"RUNNING_MODAL"}

            @override
            def exit(self, context: bpy.types.Context, cancel: bool | None) -> None:
                gesture, self.gesture = self.gesture, None
                if cancel is True and gesture is not None:
                    reports.faults(gesture[0].cancel())

        return (Dragged,)


# --- [GIZMOS]


class Gizmo[S](msgspec.Struct, frozen=True, kw_only=True):
    """Gizmo of one of Blender's types or an own shape, placed by the matrix it gets from the group's state and hidden without one.

    `target` is the value it edits, values by target name, or the operators a drag runs. `colors` gives its color and its color under the pointer.
    `invoke_prepare` fills the operators before a drag starts.
    """

    kind: str | GizmoShape
    matrix: Callable[[S], Outcome[Option[mathutils.Matrix]]]
    target: Target[S] | Mapping[str, Target[S]] | tuple[OperatorCall, ...] = ()
    properties: Mapping[str, object] = MappingProxyType({})
    icon: Icon | None = None
    colors: Callable[[bpy.types.ThemeUserInterface], tuple[Shade, Shade]] = lambda ui: ((*display_color(ui.gizmo_primary)[:3], 0.5), ui.gizmo_hi)
    invoke_prepare: Callable[[bpy.types.Context, bpy.types.Gizmo, S, tuple[bpy.types.OperatorProperties, ...]], Outcome[None]] | None = None


class GizmoGroup[S](Keyed, frozen=True, kw_only=True):
    """Gizmos of one editor region over a state read each redraw."""

    space: "rna_enums.SpaceTypeItems"
    gizmos: tuple[Gizmo[S], ...]
    read: Callable[[Addon, bpy.types.Context], Outcome[Option[S]]]
    region: "rna_enums.RegionTypeItems" = "WINDOW"
    condition: Condition | None = None
    keymap: str | None = None
    options: frozenset[Literal["3D", "SCALE", "DEPTH_3D", "SELECT", "PERSISTENT", "SHOW_MODAL_ALL", "EXCLUDE_MODAL", "TOOL_INIT", "TOOL_FALLBACK_KEYMAP", "VR_REDRAWS"]] = frozenset({"PERSISTENT"})

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Icons, settings and operators the gizmos reach."""

        def reached(target: Target[S] | Mapping[str, Target[S]] | tuple[OperatorCall, ...]) -> Iterable[object]:
            return target if isinstance(target, tuple) else target.values() if isinstance(target, Mapping) else (target,)

        return tuple(held for gizmo in self.gizmos for held in (*icon_declarations(option.of_optional(gizmo.icon)), *declared_by(reached(gizmo.target))))

    def declarations(self, addon: Addon, /) -> Outcome[Declarations]:
        """Acquires the shapes, then the group class."""
        shapes = tuple(gizmo.kind for gizmo in self.gizmos if isinstance(gizmo.kind, GizmoShape))
        location: Outcome[Location | None] = Ok(None) if self.keymap is None else nesting(self.keymap).map(lambda found: found[0])
        return location.map(lambda keymap: (*shapes, Interface(partial(_group_class, self, addon, keymap))))

    @contextmanager
    def ensured(self, addon: Addon, /) -> Generator[Outcome[None]]:
        """Shows a group without `PERSISTENT` in every region of its type for the scope."""
        name = addon.name(bpy.types.GizmoGroup, self.key)
        added = bpy_call(name, bpy.types.WindowManager.gizmo_group_type_ensure, name)
        try:
            yield added
        finally:
            if added.is_ok():
                bpy.types.WindowManager.gizmo_group_type_unlink_delayed(name)


@dataclass(slots=True, kw_only=True)
class _LiveGizmo[S]:
    gizmo: bpy.types.Gizmo
    model: Gizmo[S]
    paths: tuple[tuple[str, Finder], ...]
    computed: tuple[TargetSync[S], ...]
    operators: tuple[bpy.types.OperatorProperties, ...]
    icon: LayoutIcon
    attached: bool = True

    def attach(self, addon: Addon, context: bpy.types.Context) -> None:
        def bound(name: str, find: Finder) -> Outcome[bool]:
            match find(context, context):
                case Some((descriptor, owner)):
                    index = descriptor.array_index.default_value(-1)
                    return bpy_call(self.gizmo, self.gizmo.target_set_prop, name, owner, descriptor.prop.identifier, index=index).map(lambda _: True)
                case _:
                    return Ok(False)

        if self.paths and not self.gizmo.is_modal:
            self.attached = addon.log.to_option(accumulated(starmap(bound, self.paths))).map(all).default_value(value=False)

    def position(self, addon: Addon, state: Option[S]) -> None:
        gizmo = self.gizmo
        if gizmo.is_modal and (self.paths or self.computed):
            return
        matrix = state.bind(lambda held: addon.log.to_option(self.model.matrix(held)).default_value(NOTHING)) if self.attached else NOTHING
        shown = state if matrix.is_some() else NOTHING
        bound = not self.computed or addon.log.to_option(accumulated(sync(shown) for sync in self.computed)).is_some()
        gizmo.hide = matrix.is_none() or not bound
        if isinstance(matrix, Some):
            gizmo.matrix_basis = matrix.value

    def draw(self, addon: Addon, theme: Theme, ui: bpy.types.ThemeUserInterface, state: Option[S]) -> None:
        self.position(addon, state)
        gizmo = self.gizmo
        if not gizmo.hide:
            color, highlight = map(display_color, self.model.colors(ui))
            gizmo.color, gizmo.alpha = color[:3], color[3]
            gizmo.color_highlight, gizmo.alpha_highlight = highlight[:3], highlight[3]
            if self.icon.value is not None:
                addon.log.faults(_assigned(gizmo, "icon_value", self.icon.value(theme.text_hi if gizmo.is_highlight else theme.text)))

    def invoked(self, addon: Addon, context: bpy.types.Context, state: Option[S]) -> None:
        self.attach(addon, context)
        self.position(addon, state)
        if (prepare := self.model.invoke_prepare) is not None:
            seq.iter(lambda held: addon.log.faults(prepare(context, self.gizmo, held, self.operators)))(state.to_list())


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [HANDLES]


def point_handle[S](
    target: TargetHandler[S, tuple[float, ...]], /, *, size: float, origin: Callable[[S], tuple[float, float]] | None = None, style: Literal["RING_2D", "CROSS_2D"] = "RING_2D", snap: bool = False
) -> Gizmo[S]:
    """Returns a handle dragging a world point, or a pixel offset from the `origin` of a 2D editor."""
    world = origin is None
    return Gizmo(
        kind="GIZMO_GT_move_3d",
        matrix=lambda state: Ok(Some(mathutils.Matrix.Identity(4) if origin is None else mathutils.Matrix.Translation((*origin(state), 0.0)))),
        target=target,
        properties={"scale_basis": size, "draw_style": style, "draw_options": {"ALIGN_VIEW"} if world else set(), "use_snap": world and snap, "use_draw_modal": True},
    )


def transform_handles[S](frame: Callable[[S], Outcome[Option[mathutils.Matrix]]], /, *, size: float = 1.0) -> tuple[Gizmo[S], ...]:
    """Returns handles that move, rotate and scale the selection along the axes of a world-space frame."""

    def handle(axis: int, kind: str, operator: OperatorFunction, settings: Mapping[str, OperatorValue], style: Mapping[str, object]) -> Gizmo[S]:
        along = tuple(index == axis for index in range(3))
        facing = mathutils.Vector(tuple(map(float, along))).to_track_quat("Z", "Y")

        def oriented(matrix: mathutils.Matrix) -> mathutils.Matrix:
            return mathutils.Matrix.LocRotScale(matrix.translation.to_tuple(), matrix.to_quaternion() @ facing, None)

        def prepare(_context: bpy.types.Context, _gizmo: bpy.types.Gizmo, state: S, operators: tuple[bpy.types.OperatorProperties, ...]) -> Outcome[None]:
            native = operators[0]

            def configured(matrix: mathutils.Matrix) -> Outcome[None]:
                center = (("center_override", matrix.translation),) if "center_override" in rna_definition(native).properties else ()
                return accumulated(_assigned(native, member, value) for member, value in (("orient_matrix", matrix.to_quaternion().to_matrix()), *center)).map(lambda _: None)

            return frame(state).bind(lambda held: held.map(configured).default_value(Ok(None)))

        return Gizmo(
            kind=kind,
            matrix=lambda state: frame(state).map(lambda held: held.map(oriented)),
            target=(OperatorCall(operator, {"constraint_axis": along, "release_confirm": True, **settings}),),
            properties={"scale_basis": size, "use_draw_modal": True, "use_tooltip": True, **style},
            colors=lambda ui: ((*display_color((ui.axis_x, ui.axis_y, ui.axis_z)[axis])[:3], 0.65), (ui.axis_x, ui.axis_y, ui.axis_z)[axis]),
            invoke_prepare=prepare,
        )

    return tuple(
        handle(axis, kind, operator, settings, style)
        for axis, direction in enumerate(("X", "Y", "Z"))
        for kind, operator, settings, style in (
            ("GIZMO_GT_arrow_3d", bpy.ops.transform.translate, {}, {"length": 1.25}),
            ("GIZMO_GT_dial_3d", bpy.ops.transform.rotate, {"orient_axis": direction}, {}),
            ("GIZMO_GT_arrow_3d", bpy.ops.transform.resize, {}, {"length": 0.65, "draw_style": "BOX"}),
        )
    )


# --- [REGISTRATION]


def _group_class[S](group: GizmoGroup[S], addon: Addon, keymap: Location | None) -> Outcome[tuple[type[bpy.types.GizmoGroup]]]:
    reports = addon.log

    def read(context: bpy.types.Context) -> Option[S]:
        return reports.to_option(group.read(addon, context)).default_value(NOTHING)

    def classed(builders: tuple[Callable[[bpy.types.GizmoGroup], Option[_LiveGizmo[S]]], ...]) -> tuple[type[bpy.types.GizmoGroup]]:
        class NativeGroup(bpy.types.GizmoGroup):
            bl_idname = addon.name(bpy.types.GizmoGroup, group.key)
            bl_label = label(group.key)
            bl_space_type = group.space
            bl_region_type = group.region

            _live: dict[int, _LiveGizmo[S]]

            @override
            @classmethod
            def poll(cls, context: bpy.types.Context) -> bool:
                return group.condition is None or group.condition.holds(context)

            @override
            def setup(self, context: bpy.types.Context) -> None:
                self._live = {held.gizmo.as_pointer(): held for build in builders for held in build(self).to_list()}

            @override
            def refresh(self, context: bpy.types.Context) -> None:
                seq.iter(lambda held: held.attach(addon, context))(self._live.values())

            @override
            def draw_prepare(self, context: bpy.types.Context) -> None:
                metrics = Metrics.read(context)
                theme = Theme(space=group.space, region=group.region, preferences=metrics.preferences)
                state = read(context)
                seq.iter(lambda held: held.draw(addon, theme, metrics.theme.user_interface, state))(self._live.values())

            @override
            def invoke_prepare(self, context: bpy.types.Context, gizmo: bpy.types.Gizmo) -> None:
                if (held := self._live.get(gizmo.as_pointer())) is not None:
                    held.invoked(addon, context, read(context))

        NativeGroup.bl_options = set(group.options)
        if keymap is None:
            return (NativeGroup,)

        class Keymapped(NativeGroup):
            @override
            @classmethod
            def setup_keymap(cls, keyconfig: bpy.types.KeyConfig) -> bpy.types.KeyMap:
                return keyconfig.keymaps.new(keymap[0], space_type=keymap[1], region_type=keymap[2])

        return (Keymapped,)

    return accumulated(_builder(gizmo, addon) for gizmo in group.gizmos).map(classed)


def _builder[S](model: Gizmo[S], addon: Addon) -> Outcome[Callable[[bpy.types.GizmoGroup], Option[_LiveGizmo[S]]]]:
    defaults: Mapping[str, float | tuple[float, ...]]
    match model.kind:
        case GizmoShape(key=key, targets=lengths, drag=drag):
            kind = addon.name(bpy.types.Gizmo, key)
            defaults = {target: 0.0 if length == 1 else (0.0,) * length for target, length in lengths.items()}
            dragged = drag is not None
        case str(kind):
            defaults = dict((_NATIVE_TARGETS[kind],)) if kind in _NATIVE_TARGETS else {}
            dragged = False

    target = model.target
    calls: tuple[ResolvedCall, ...] = ()
    named: Mapping[str, Target[S]] = {}
    if isinstance(target, DataPath | TargetHandler):
        if len(defaults) != 1:
            return Error(Fault.of(Reason.ABSENT, kind, member="single target"))
        named = dict.fromkeys(defaults, target)
    elif _runs_operators(target):
        calls = tuple(call.resolved(addon) for call in target)
    else:
        named = target

    def located(name: str, path: DataPath) -> Outcome[tuple[str, Finder]]:
        return path.finder(addon).map(lambda find: (name, find))

    def handled(name: str, handler: TargetHandler[S, float] | TargetHandler[S, tuple[float, ...]]) -> Outcome[Callable[[bpy.types.Gizmo], TargetSync[S]]]:
        fallback = handler.fallback if handler.fallback is not None else defaults.get(name)
        return Error(Fault.of(Reason.ABSENT, kind, member=name)) if fallback is None else Ok(lambda gizmo: handler.synced(gizmo, name, fallback, addon))

    def built(paths: tuple[tuple[str, Finder], ...], handlers: tuple[Callable[[bpy.types.Gizmo], TargetSync[S]], ...], icon: LayoutIcon, owner: bpy.types.GizmoGroup) -> Option[_LiveGizmo[S]]:
        def live(gizmo: bpy.types.Gizmo) -> Option[_LiveGizmo[S]]:
            properties = {"use_undo": bool(named) or dragged, **model.properties}
            ready = combined(_operators(gizmo, calls), accumulated(_assigned(gizmo, name, value) for name, value in properties.items())).map(
                lambda operators, _: _LiveGizmo(gizmo=gizmo, model=model, paths=paths, computed=tuple(bind(gizmo) for bind in handlers), operators=operators, icon=icon)
            )
            if ready.is_error():
                owner.gizmos.remove(gizmo)
            return addon.log.to_option(ready)

        return addon.log.to_option(bpy_call(kind, owner.gizmos.new, kind)).bind(live)

    paths = accumulated(located(name, held) for name, held in named.items() if isinstance(held, DataPath))
    handlers = accumulated(handled(name, held) for name, held in named.items() if not isinstance(held, DataPath))
    return combined(paths, handlers, LayoutIcon.of(addon, model.icon)).map(partial(partial, built))


def _like[V: (float, tuple[float, ...])](value: float | tuple[float, ...], sample: V, /) -> TypeIs[V]:
    return isinstance(value, tuple) == isinstance(sample, tuple)


def _runs_operators[S](target: Mapping[str, Target[S]] | tuple[OperatorCall, ...], /) -> TypeIs[tuple[OperatorCall, ...]]:
    return isinstance(target, tuple)


def _assigned(struct: bpy.types.Gizmo | bpy.types.OperatorProperties, member: str, value: object, /) -> Outcome[None]:
    return assign(struct, member, set(value) if isinstance(value, frozenset) else value).map(lambda _: None).map_error(lambda error: Fault.of(BlenderReason.REFUSED, struct, error, member=member))


def _operators(gizmo: bpy.types.Gizmo, calls: tuple[ResolvedCall, ...], /) -> Outcome[tuple[bpy.types.OperatorProperties, ...]]:
    return accumulated(
        bpy_call(operator.idname, gizmo.target_set_operator, operator.idname, index=index).bind(lambda properties: operator.written(properties).map(lambda _: properties))
        for index, operator in enumerate(calls)
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Drag", "Gizmo", "GizmoGroup", "GizmoShape", "TargetHandler", "point_handle", "transform_handles"]
