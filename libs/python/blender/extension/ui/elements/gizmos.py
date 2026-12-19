"""Native gizmo groups, named targets, and custom drag geometry."""

from collections.abc import Callable, Generator, Iterable, Mapping, Sequence
from contextlib import contextmanager, ExitStack
from dataclasses import dataclass
from functools import cache, partial
from itertools import batched, pairwise, starmap
from types import MappingProxyType
from typing import final, Literal, override, Self, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import mathutils
from mathutils.geometry import intersect_point_line_segment, intersect_point_tri_2d
import msgspec

from rasm.records.faults import accumulated, combined, Fault, Outcome, paired, Reason
from rasm.records.fields import label

from ...commands.keymaps import Location, nesting
from ...commands.modal import Press, Travel
from ...commands.native import Operation
from ...commands.placements import filled, Pairs, Placement
from ...data.lifecycle.acquisitions import Classes, Tier
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import acquired_rows, Acquisitions, Declaration
from ...data.rna.conditions import Condition, satisfied
from ...data.rna.descriptors import assign, Descriptor
from ...data.rna.paths import rna, rna_definition, Struct
from ...errors import HostReason
from ..layout.members import At, Member, resolved_at, ResolvedMember
from ..resources.icons import Icon, Icons, IconValue
from ..resources.theme import display_color, Metrics, Shade, Theme

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type TargetValue = float | tuple[float, ...]
type Target[S] = Member | TargetHandler[S]
type BoundTarget[S] = tuple[str, Member[type[Struct]] | ResolvedMember | TargetHandler[S], TargetValue]
type OperatorSlots = tuple[bpy.types.OperatorProperties, ...]


# --- [CONSTANTS] ------------------------------------------------------------------------


_STOCK_TARGETS = MappingProxyType({
    "GIZMO_GT_arrow_3d": ("offset", 0.0),
    "GIZMO_GT_dial_3d": ("offset", 0.0),
    "GIZMO_GT_move_3d": ("offset", (0.0,) * 3),
    **dict.fromkeys(("GIZMO_GT_cage_2d", "GIZMO_GT_cage_3d"), ("matrix", tuple(component for row in mathutils.Matrix.Identity(4) for component in row))),
})

# --- [MODELS] ---------------------------------------------------------------------------


@final
class TargetHandler[S = bpy.types.Context](msgspec.Struct, frozen=True, kw_only=True):
    """Gizmo target installed once in `setup()` reading the latest draw state cell and writing through live context."""

    get: Callable[[S], TargetValue]
    set: Callable[[bpy.types.Context, TargetValue], Outcome[None]]
    range: Option[Callable[[S], tuple[float, float]]] = NOTHING
    fallback: Option[TargetValue] = NOTHING

    @classmethod
    def vector(
        cls,
        *,
        read: Callable[[S], tuple[float, ...]],
        write: Callable[[bpy.types.Context, tuple[float, ...]], Outcome[None]],
        fallback: Option[tuple[float, ...]] = NOTHING,
        limits: Option[Callable[[S], tuple[float, float]]] = NOTHING,
    ) -> Self:
        """Binds a Blender array target to a tuple setter."""
        return cls(
            get=read, fallback=fallback, range=limits, set=lambda context, value: write(context, value) if isinstance(value, tuple) else Error(Fault.of(Reason.OUTSIDE, value, member="array target"))
        )

    @classmethod
    def scalar(
        cls, *, read: Callable[[S], float], write: Callable[[bpy.types.Context, float], Outcome[None]], fallback: Option[float] = NOTHING, limits: Option[Callable[[S], tuple[float, float]]] = NOTHING
    ) -> Self:
        """Binds a Blender scalar target to a float setter."""
        return cls(
            get=read, fallback=fallback, range=limits, set=lambda context, value: Error(Fault.of(Reason.OUTSIDE, value, member="scalar target")) if isinstance(value, tuple) else write(context, value)
        )


class Drag(msgspec.Struct, frozen=True, kw_only=True):
    """An edit bound to the owner and initial value captured at press."""

    move: Callable[[Travel], Outcome[None]]
    cancel: Callable[[], Outcome[None]]


class Shape(msgspec.Struct, frozen=True, kw_only=True):
    """Custom gizmo geometry shared by drawing and native highlight selection."""

    key: Key
    primitive: Literal["POINTS", "LINES", "TRIS", "LINE_STRIP"]
    vertices: tuple[tuple[float, ...], ...]
    targets: Mapping[str, int] = MappingProxyType({})
    drag: Option[Callable[[bpy.types.Gizmo, bpy.types.Context], Outcome[Option[Drag]]]] = NOTHING

    def _picked(self, matrix: mathutils.Matrix, point: mathutils.Vector, margin: float) -> bool:
        points = tuple((matrix @ mathutils.Vector(vertex).to_3d()).to_2d() for vertex in self.vertices)
        match self.primitive:
            case "POINTS":
                return any((point - vertex).length_squared <= margin * margin for vertex in points)
            case "TRIS":
                return any(intersect_point_tri_2d(point, a, b, c) for a, b, c in batched(points, 3, strict=True))
            case "LINES" | "LINE_STRIP" as primitive:
                edges = batched(points, 2, strict=True) if primitive == "LINES" else pairwise(points)
                return any(intersect_point_line_segment(point, a, b)[1] <= margin for a, b in edges)

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns the gizmo type class drawing the shape, dragging through `drag` while one is stated."""
        batch = cache(partial(bpy.types.Gizmo.new_custom_shape, self.primitive, self.vertices))
        reports, geometry = identity.telemetry, self
        name = identity.name(bpy.types.Gizmo, self.key)

        class Shaped(bpy.types.Gizmo):
            bl_idname = name
            bl_target_properties = tuple({"id": target, "type": "FLOAT", "array_length": length} for target, length in geometry.targets.items())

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
                return 0 if location is not None and geometry._picked(self.matrix_world, mathutils.Vector(location), margin) else -1

        class Dragged(Shaped):
            __slots__ = ("gesture",)

            gesture: tuple[Drag, Press, frozenset[Literal["PRECISE", "SNAP"]]] | None

            @override
            def invoke(self, context: bpy.types.Context, event: bpy.types.Event) -> set["rna_enums.OperatorReturnItems"]:
                match geometry.drag.bind(lambda start: reports.settled(start(self, context)).bind(lambda ready: ready)):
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
                        return {"RUNNING_MODAL"} if reports.settled(result).is_some() else {"CANCELLED"}
                    case _:
                        return {"RUNNING_MODAL"}

            @override
            def exit(self, context: bpy.types.Context, cancel: bool | None) -> None:
                gesture, self.gesture = self.gesture, None
                if cancel is True and gesture is not None:
                    reports.faulted(gesture[0].cancel())

        return (Dragged if self.drag.is_some() else Shaped,)


class Gizmo[S = bpy.types.Context](msgspec.Struct, frozen=True, kw_only=True):
    """Gizmo of a stock type or custom shape placed each redraw, bound to a member, a target handler, or operators."""

    kind: str | Shape
    place: Callable[[S], Outcome[Option[mathutils.Matrix]]]
    bind: Target[S] | Mapping[str, Target[S]] | tuple[Placement, ...] = ()
    properties: Mapping[str, object] = MappingProxyType({})
    icon: Option[Icon] = NOTHING
    role: Callable[[bpy.types.ThemeUserInterface], tuple[Shade, Shade]] = lambda ui: ((*display_color(ui.gizmo_primary)[:3], 0.5), ui.gizmo_hi)
    prepare: Option[Callable[[bpy.types.Context, bpy.types.Gizmo, S, OperatorSlots], Outcome[None]]] = NOTHING


class GizmoGroup[S = bpy.types.Context](msgspec.Struct, frozen=True, kw_only=True):
    """Gizmo group of parts in one editor region, installing target handlers once in `setup()`."""

    # --- [STATE]

    key: Key
    space: "rna_enums.SpaceTypeItems"
    gizmos: tuple[Gizmo[S], ...]
    read: Callable[[bpy.types.Context], Outcome[Option[S]]]
    region: "rna_enums.RegionTypeItems" = "WINDOW"
    condition: Option[Condition] = NOTHING
    keymap: Option[str] = NOTHING
    options: frozenset[Literal["3D", "SCALE", "DEPTH_3D", "SELECT", "PERSISTENT", "SHOW_MODAL_ALL", "EXCLUDE_MODAL", "TOOL_INIT", "TOOL_FALLBACK_KEYMAP", "VR_REDRAWS"]] = frozenset({"PERSISTENT"})

    # --- [REGISTRATION]

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Icon sets, member attachments, and commands the parts hold."""
        return tuple(held for part in self.gizmos for held in (*Icons.declarations(part.icon), *acquired_rows(_declarations(part.bind))))

    def acquisitions(self, identity: Identity) -> Outcome[Acquisitions]:
        """Returns each custom shape, then the group class built when the interface tier opens and its icons resolve."""
        located = self.keymap.map(lambda name: nesting(name).map(lambda found: Some(found[0]))).default_value(Ok(NOTHING))
        shapes = tuple(part.kind for part in self.gizmos if isinstance(part.kind, Shape))
        return located.map(lambda keymap: (*shapes, (Tier.INTERFACE, Classes(build=partial(_grouped, self, identity, keymap)))))

    # --- [LINKING]

    @contextmanager
    def ensured(self, identity: Identity) -> Generator[Outcome[None]]:
        """Links a group without `PERSISTENT` into every region of its type for the scope."""
        name = identity.name(bpy.types.GizmoGroup, self.key)
        with ExitStack() as stack:
            yield (
                catch(bpy.types.WindowManager.gizmo_group_type_ensure, exception=RuntimeError)(name)
                .map(lambda _: stack.callback(bpy.types.WindowManager.gizmo_group_type_unlink_delayed, name))
                .map(lambda _: None)
                .map_error(partial(Fault.of, HostReason.REFUSED, name))
            )


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [HANDLES]


def point_handle[S](bind: TargetHandler[S], *, size: float, space: Option[Callable[[S], Outcome[Option[mathutils.Matrix]]]] = NOTHING, world: bool = False, snap: bool = False) -> Gizmo[S]:
    """Presents a native move grip for a three-component point in editor or world coordinates."""
    return Gizmo(
        kind="GIZMO_GT_move_3d",
        place=space.default_value(lambda _: Ok(Some(mathutils.Matrix.Identity(4)))),
        bind=bind,
        properties={"scale_basis": size, "draw_style": "RING_2D", "draw_options": {"ALIGN_VIEW"} if world else set(), "use_snap": world and snap, "use_draw_modal": True},
    )


def transform_handles[S](frame: Callable[[S], Outcome[Option[mathutils.Matrix]]], *, size: float = 1.0) -> tuple[Gizmo[S], ...]:
    """Native axial translate, rotate, and scale handles about an orthonormal world-space frame."""

    def part(axis: int, kind: str, operator: Operation, placement: Placement, style: Mapping[str, object]) -> Gizmo[S]:
        def placed(snapshot: S) -> Outcome[Option[mathutils.Matrix]]:
            def orient(matrix: mathutils.Matrix) -> mathutils.Matrix:
                basis = matrix.to_quaternion()
                forward = mathutils.Vector(tuple(float(index == axis) for index in range(3)))
                facing = forward.to_track_quat("Z", "Y")
                oriented = (basis @ facing).to_matrix().to_4x4()
                oriented.translation = matrix.translation
                return oriented

            return frame(snapshot).map(lambda held: held.map(orient))

        def prepare(_context: bpy.types.Context, _gizmo: bpy.types.Gizmo, snapshot: S, operators: OperatorSlots) -> Outcome[None]:
            def configure(matrix: mathutils.Matrix) -> Outcome[None]:
                native = operators[0]
                return accumulated(
                    assign(native, member, value).map_error(lambda error: Fault.of(HostReason.REFUSED, operator, error, member=member))
                    for member, value in (
                        ("orient_matrix", matrix.to_quaternion().to_matrix()),
                        *((("center_override", matrix.translation),) if "center_override" in rna_definition(native).properties else ()),
                    )
                ).map(lambda _: None)

            return frame(snapshot).bind(lambda held: held.map(configure).default_value(Ok(None)))

        return Gizmo(
            kind=kind,
            place=placed,
            bind=(placement,),
            properties={"scale_basis": size, "use_draw_modal": True, "use_tooltip": True, **style},
            role=lambda ui: ((*display_color((ui.axis_x, ui.axis_y, ui.axis_z)[axis])[:3], 0.65), (ui.axis_x, ui.axis_y, ui.axis_z)[axis]),
            prepare=Some(prepare),
        )

    return tuple(
        part(axis, kind, operator, Placement(operator, {"constraint_axis": tuple(index == axis for index in range(3)), "release_confirm": True, **settings}), style)
        for axis, direction in enumerate(("X", "Y", "Z"))
        for kind, operator, settings, style in (
            ("GIZMO_GT_arrow_3d", bpy.ops.transform.translate, {}, {"length": 1.25}),
            ("GIZMO_GT_dial_3d", bpy.ops.transform.rotate, {"orient_axis": direction}, {}),
            ("GIZMO_GT_arrow_3d", bpy.ops.transform.resize, {}, {"length": 0.65, "draw_style": "BOX"}),
        )
    )


# --- [CLASSES]


@dataclass(slots=True, kw_only=True)
class _Placed[S]:
    gizmo: bpy.types.Gizmo
    model: Gizmo[S]
    targets: tuple[BoundTarget[S], ...]
    operators: OperatorSlots
    icon: Option[IconValue]
    ready: bool
    attached: bool = False

    def attach(self, identity: Identity, context: bpy.types.Context) -> None:
        if self.ready and not self.gizmo.is_modal:
            self.attached = identity.telemetry.settled(_attach(self.gizmo, self.targets, context)).default_value(value=False)

    def draw(self, identity: Identity, theme: Theme, ui: bpy.types.ThemeUserInterface, state: Option[S]) -> None:
        gizmo = self.gizmo
        matrix = state.bind(lambda snapshot: identity.telemetry.settled(self.model.place(snapshot)).default_value(NOTHING)) if self.attached else NOTHING
        gizmo.hide = matrix.is_none()

        if isinstance(matrix, Some):
            basis = matrix.value
            gizmo.matrix_basis = basis
            color, highlight = map(display_color, self.model.role(ui))
            gizmo.color, gizmo.alpha = color[:3], color[3]
            gizmo.color_highlight, gizmo.alpha_highlight = highlight[:3], highlight[3]
            if isinstance(self.icon, Some):
                text = theme.text_hi if gizmo.is_highlight else theme.text
                identity.telemetry.faulted(_property(gizmo, "icon_value", self.icon.value(text)))

    def invoking(self, identity: Identity, context: bpy.types.Context, state: Option[S]) -> None:
        self.attach(identity, context)
        match state, self.model.prepare:
            case Some(snapshot), Some(prepare):
                identity.telemetry.faulted(prepare(context, self.gizmo, snapshot, self.operators))
            case _:
                pass


def _grouped[S](group: GizmoGroup[S], identity: Identity, keymap: Option[Location]) -> Outcome[tuple[type[bpy.types.GizmoGroup]]]:
    reports, name = identity.telemetry, identity.name(bpy.types.GizmoGroup, group.key)

    def read(context: bpy.types.Context) -> Option[S]:
        return reports.settled(group.read(context)).default_value(NOTHING)

    def classed(parts: tuple[tuple[Gizmo[S], tuple[BoundTarget[S], ...], Option[IconValue]], ...]) -> tuple[type[bpy.types.GizmoGroup]]:
        def added(owner: bpy.types.GizmoGroup, cell: list[Option[S]], model: Gizmo[S], targets: tuple[BoundTarget[S], ...], icon: Option[IconValue]) -> _Placed[S]:
            kind = identity.name(bpy.types.Gizmo, model.kind.key) if isinstance(model.kind, Shape) else model.kind
            gizmo = owner.gizmos.new(kind)
            undo = bool(targets) or (isinstance(model.kind, Shape) and model.kind.drag.is_some())
            operators = _operators(gizmo, tuple(placement.resolved(identity) for placement in _declarations(model.bind) if isinstance(placement, Placement)))
            properties = accumulated(_property(gizmo, key, value) for key, value in {"use_undo": undo, **model.properties}.items())
            handlers = accumulated(_install(handler, gizmo, key, cell, identity, default) for key, handler, default in targets if isinstance(handler, TargetHandler))
            ready = reports.settled(paired(operators, properties, handlers))
            return _Placed(gizmo=gizmo, model=model, targets=targets, operators=operators.default_value(()), icon=icon, ready=ready.is_some())

        class NativeGroup(bpy.types.GizmoGroup):
            bl_idname = name
            bl_label = label(group.key)
            bl_space_type = group.space
            bl_region_type = group.region

            _cell: list[Option[S]]
            _parts: dict[int, _Placed[S]]

            @override
            @classmethod
            def poll(cls, context: bpy.types.Context) -> bool:
                return satisfied(group.condition, context)

            @override
            def setup(self, context: bpy.types.Context) -> None:
                self._cell = [read(context)]
                self._parts = {placed.gizmo.as_pointer(): placed for part in parts for placed in (added(self, self._cell, *part),)}

            @override
            def refresh(self, context: bpy.types.Context) -> None:
                seq.iter(lambda part: part.attach(identity, context))(self._parts.values())

            @override
            def draw_prepare(self, context: bpy.types.Context) -> None:
                metrics = Metrics.read(context)
                theme = Theme(space=group.space, region=group.region, preferences=metrics.preferences)
                state = read(context)
                self._cell[0] = state
                seq.iter(lambda part: part.draw(identity, theme, metrics.ui, state))(self._parts.values())

            @override
            def invoke_prepare(self, context: bpy.types.Context, gizmo: bpy.types.Gizmo) -> None:
                state = read(context)
                self._cell[0] = state
                if (part := self._parts.get(gizmo.as_pointer())) is not None:
                    part.invoking(identity, context, state)

        def keymapped(location: Location) -> type[NativeGroup]:
            class Keymapped(NativeGroup):
                @override
                @classmethod
                def setup_keymap(cls, keyconfig: bpy.types.KeyConfig) -> bpy.types.KeyMap:
                    return keyconfig.keymaps.new(location[0], space_type=location[1], region_type=location[2])

            return Keymapped

        NativeGroup.bl_options = set(group.options)
        return (keymap.map(keymapped).default_value(NativeGroup),)

    return accumulated(combined(lambda targets, icon: (part, targets, icon), _targets(part, identity), Icons.value(identity, part.icon)) for part in group.gizmos).map(classed)


# --- [TARGETS]


def _targets[S](model: Gizmo[S], identity: Identity) -> Outcome[tuple[BoundTarget[S], ...]]:
    defaults = (
        {key: 0.0 if length == 1 else (0.0,) * length for key, length in model.kind.targets.items()}
        if isinstance(model.kind, Shape)
        else dict((_STOCK_TARGETS[model.kind],))
        if model.kind in _STOCK_TARGETS
        else {}
    )

    def bound(key: str, target: Target[S]) -> Outcome[BoundTarget[S]]:
        fallback = option.of_optional(defaults.get(key)).or_else(target.fallback if isinstance(target, TargetHandler) else Some(0.0))
        return paired(
            target.located(identity).bind(lambda member: member.bound()) if isinstance(target, Member) else Ok(target),
            fallback.to_result_with(partial(Fault.of, Reason.ABSENT, model.kind, member=key)),
        ).map(lambda found: (key, *found))

    match model.bind:
        case tuple():
            return Ok(())
        case Member() | TargetHandler() as target:
            match tuple(defaults):
                case (key,):
                    return bound(key, target).map(lambda found: (found,))
                case _:
                    return Error(Fault.of(Reason.ABSENT, model.kind, member="single target"))
        case targets:
            return accumulated(starmap(bound, targets.items()))


def _install[S](handler: TargetHandler[S], gizmo: bpy.types.Gizmo, key: str, cell: list[Option[S]], identity: Identity, default: TargetValue) -> Outcome[None]:
    def get() -> TargetValue:
        return cell[0].map(handler.get).default_with(lambda: handler.fallback.default_value(default))

    def set_value(value: TargetValue) -> None:
        identity.telemetry.faulted(handler.set(bpy.context, value))

    def extent() -> tuple[float, float]:
        return cell[0].map2(lambda state, read: read(state), handler.range).default_value((0.0, 0.0))

    return _native(gizmo, key, lambda: gizmo.target_set_handler(key, get=get, set=set_value, range=extent if handler.range.is_some() else None))


def _declarations[S](binding: Target[S] | Mapping[str, Target[S]] | tuple[Placement, ...]) -> Iterable[object]:
    match binding:
        case tuple():
            return binding
        case Mapping():
            return binding.values()
        case _:
            return (binding,)


def _native[T](gizmo: bpy.types.Gizmo, member: str, action: Callable[[], T]) -> Outcome[T]:
    try:
        return Ok(action())
    except (RuntimeError, TypeError, ValueError) as error:
        return Error(Fault.of(HostReason.REFUSED, gizmo, error, member=member))


def _property(gizmo: bpy.types.Gizmo, member: str, value: object) -> Outcome[None]:
    return assign(gizmo, member, set(value) if isinstance(value, frozenset) else value).map_error(lambda error: Fault.of(HostReason.REFUSED, gizmo, error, member=member))


def _attach[S](gizmo: bpy.types.Gizmo, targets: tuple[BoundTarget[S], ...], context: bpy.types.Context) -> Outcome[bool]:
    def attach(key: str, setting: Descriptor, at: At) -> Outcome[bool]:
        return _native(gizmo, rna(setting.path), lambda: gizmo.target_set_prop(key, *at, index=setting.index.default_value(-1))).map(lambda _: True)

    return accumulated(
        resolved_at(member, context, context).bind(lambda held: held.starmap(partial(attach, key)).default_with(lambda: Ok(False)))
        for key, member, _ in targets
        if isinstance(member, Member | ResolvedMember)
    ).map(all)


def _operators(gizmo: bpy.types.Gizmo, placements: tuple[tuple[str, Pairs], ...]) -> Outcome[OperatorSlots]:
    return accumulated(
        _native(gizmo, placed[0], partial(gizmo.target_set_operator, placed[0], index=index)).bind(lambda props: filled(placed, props).map(lambda _: props)) for index, placed in enumerate(placements)
    )
