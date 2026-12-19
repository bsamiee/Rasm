"""Native gizmo groups, named targets, and custom drag geometry."""

from collections.abc import Callable, Generator, Iterable, Mapping, Sequence
from contextlib import contextmanager, ExitStack
from dataclasses import dataclass
from functools import cache, partial
from itertools import batched, chain, pairwise, starmap
from types import MappingProxyType
from typing import final, Literal, override, Self, TYPE_CHECKING, TypeIs

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import mathutils
from mathutils.geometry import intersect_point_line_segment, intersect_point_tri_2d
import msgspec

from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import label

from ...commands.keymaps import Location, nesting
from ...commands.modal import Press, Travel
from ...commands.native import Operation, Setting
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
type RnaTarget = tuple[str, Member[type[Struct]] | ResolvedMember]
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
        points = ((matrix @ mathutils.Vector(vertex).to_3d()).to_2d() for vertex in self.vertices)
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

        drag = geometry.drag
        if not isinstance(drag, Some):
            return (Shaped,)
        start = drag.value

        class Dragged(Shaped):
            __slots__ = ("gesture",)

            gesture: tuple[Drag, Press, frozenset[Literal["PRECISE", "SNAP"]]] | None

            @override
            def setup(self) -> None:
                self.gesture = None

            @override
            def invoke(self, context: bpy.types.Context, event: bpy.types.Event) -> set["rna_enums.OperatorReturnItems"]:
                match reports.settled(start(self, context)).bind(lambda ready: ready):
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

        return (Dragged,)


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

    def part(axis: int, kind: str, operator: Operation, settings: Mapping[str, Setting], style: Mapping[str, object]) -> Gizmo[S]:
        forward = mathutils.Vector(tuple(float(index == axis) for index in range(3)))
        facing = forward.to_track_quat("Z", "Y")

        def orient(matrix: mathutils.Matrix) -> mathutils.Matrix:
            return mathutils.Matrix.LocRotScale(matrix.translation.to_tuple(), matrix.to_quaternion() @ facing, None)

        def placed(snapshot: S) -> Outcome[Option[mathutils.Matrix]]:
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
            bind=(Placement(operator, {"constraint_axis": tuple(index == axis for index in range(3)), "release_confirm": True, **settings}),),
            properties={"scale_basis": size, "use_draw_modal": True, "use_tooltip": True, **style},
            role=lambda ui: ((*display_color((ui.axis_x, ui.axis_y, ui.axis_z)[axis])[:3], 0.65), (ui.axis_x, ui.axis_y, ui.axis_z)[axis]),
            prepare=Some(prepare),
        )

    return tuple(
        part(axis, kind, operator, settings, style)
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
    targets: tuple[RnaTarget, ...]
    operators: OperatorSlots
    icon: Option[IconValue]
    attached: bool = True

    def attach(self, identity: Identity, context: bpy.types.Context) -> None:
        if self.targets and not self.gizmo.is_modal:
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
        seq.iter(identity.telemetry.faulted)(state.map2(lambda snapshot, prepare: prepare(context, self.gizmo, snapshot, self.operators), self.model.prepare).to_list())


def _grouped[S](group: GizmoGroup[S], identity: Identity, keymap: Option[Location]) -> Outcome[tuple[type[bpy.types.GizmoGroup]]]:
    reports, name = identity.telemetry, identity.name(bpy.types.GizmoGroup, group.key)

    def read(context: bpy.types.Context) -> Option[S]:
        return reports.settled(group.read(context)).default_value(NOTHING)

    def classed(parts: tuple[Callable[[bpy.types.GizmoGroup, Callable[[], Option[S]]], Option[_Placed[S]]], ...]) -> tuple[type[bpy.types.GizmoGroup]]:
        class NativeGroup(bpy.types.GizmoGroup):
            bl_idname = name
            bl_label = label(group.key)
            bl_space_type = group.space
            bl_region_type = group.region

            _state: Option[S]
            _parts: dict[int, _Placed[S]]

            @override
            @classmethod
            def poll(cls, context: bpy.types.Context) -> bool:
                return satisfied(group.condition, context)

            @override
            def setup(self, context: bpy.types.Context) -> None:
                self._state = read(context)

                def latest() -> Option[S]:
                    return self._state

                self._parts = {placed.gizmo.as_pointer(): placed for part in parts for placed in part(self, latest).to_list()}

            @override
            def refresh(self, context: bpy.types.Context) -> None:
                seq.iter(lambda part: part.attach(identity, context))(self._parts.values())

            @override
            def draw_prepare(self, context: bpy.types.Context) -> None:
                metrics = Metrics.read(context)
                theme = Theme(space=group.space, region=group.region, preferences=metrics.preferences)
                self._state = read(context)
                seq.iter(lambda part: part.draw(identity, theme, metrics.ui, self._state))(self._parts.values())

            @override
            def invoke_prepare(self, context: bpy.types.Context, gizmo: bpy.types.Gizmo) -> None:
                self._state = read(context)
                if (part := self._parts.get(gizmo.as_pointer())) is not None:
                    part.invoking(identity, context, self._state)

        def keymapped(location: Location) -> type[NativeGroup]:
            class Keymapped(NativeGroup):
                @override
                @classmethod
                def setup_keymap(cls, keyconfig: bpy.types.KeyConfig) -> bpy.types.KeyMap:
                    return keyconfig.keymaps.new(location[0], space_type=location[1], region_type=location[2])

            return Keymapped

        NativeGroup.bl_options = set(group.options)
        return (keymap.map(keymapped).default_value(NativeGroup),)

    return accumulated(_setup(part, identity) for part in group.gizmos).map(classed)


# --- [TARGETS]


def _setup[S](model: Gizmo[S], identity: Identity) -> Outcome[Callable[[bpy.types.GizmoGroup, Callable[[], Option[S]]], Option[_Placed[S]]]]:
    match model.kind:
        case Shape(key=key, targets=definitions, drag=drag):
            kind = identity.name(bpy.types.Gizmo, key)
            defaults = {target: 0.0 if length == 1 else (0.0,) * length for target, length in definitions.items()}
            dragging = drag.is_some()
        case kind:
            defaults = dict(option.of_optional(_STOCK_TARGETS.get(kind)).to_list())
            dragging = False

    placements: tuple[tuple[str, Pairs], ...] = ()
    named: Iterable[tuple[str, Target[S]]] = ()
    binding = model.bind
    if _operator_placements(binding):
        placements = tuple(placement.resolved(identity) for placement in binding)
    elif isinstance(binding, Member | TargetHandler):
        match tuple(defaults):
            case (key,):
                named = ((key, binding),)
            case _:
                return Error(Fault.of(Reason.ABSENT, model.kind, member="single target"))
    else:
        named = binding.items()

    def prepared(key: str, target: Target[S]) -> Outcome[Callable[[bpy.types.Gizmo, Callable[[], Option[S]]], Outcome[tuple[RnaTarget, ...]]]]:
        match target:
            case Member():
                return target.located(identity).bind(lambda native: native.bound()).map(lambda bound: lambda _gizmo, _read: Ok(((key, bound),)))
            case TargetHandler():
                return (
                    target.fallback
                    .or_else(option.of_optional(defaults.get(key)))
                    .to_result_with(partial(Fault.of, Reason.ABSENT, model.kind, member=key))
                    .map(lambda fallback: partial(_install, target, key, identity, fallback))
                )

    def added(
        targets: tuple[Callable[[bpy.types.Gizmo, Callable[[], Option[S]]], Outcome[tuple[RnaTarget, ...]]], ...], icon: Option[IconValue], owner: bpy.types.GizmoGroup, read: Callable[[], Option[S]]
    ) -> Option[_Placed[S]]:
        reports = identity.telemetry
        created = reports.settled(_native(owner, kind, partial(owner.gizmos.new, kind)))
        if not isinstance(created, Some):
            return NOTHING
        gizmo = created.value
        properties = {"use_undo": bool(targets) or dragging, **model.properties}
        ready = reports.settled(
            combined(
                lambda operators, _, members: _Placed(gizmo=gizmo, model=model, targets=tuple(chain.from_iterable(members)), operators=operators, icon=icon),
                _operators(gizmo, placements),
                accumulated(_property(gizmo, name, value) for name, value in properties.items()),
                accumulated(install(gizmo, read) for install in targets),
            )
        )
        if ready.is_none():
            owner.gizmos.remove(gizmo)
        return ready

    return combined(lambda targets, icon: partial(added, targets, icon), accumulated(starmap(prepared, named)), Icons.value(identity, model.icon))


def _install[S](handler: TargetHandler[S], key: str, identity: Identity, fallback: TargetValue, gizmo: bpy.types.Gizmo, read: Callable[[], Option[S]]) -> Outcome[tuple[RnaTarget, ...]]:
    def get() -> TargetValue:
        return read().map(handler.get).default_value(fallback)

    def set_value(value: TargetValue) -> None:
        identity.telemetry.faulted(handler.set(bpy.context, value))

    def extent() -> tuple[float, float]:
        return read().map2(lambda state, limits: limits(state), handler.range).default_value((0.0, 0.0))

    return _native(gizmo, key, lambda: gizmo.target_set_handler(key, get=get, set=set_value, range=extent if handler.range.is_some() else None)).map(lambda _: ())


def _declarations[S](binding: Target[S] | Mapping[str, Target[S]] | tuple[Placement, ...]) -> Iterable[object]:
    if _operator_placements(binding):
        return binding
    return (binding,) if isinstance(binding, Member | TargetHandler) else binding.values()


def _operator_placements[S](binding: Target[S] | Mapping[str, Target[S]] | tuple[Placement, ...], /) -> TypeIs[tuple[Placement, ...]]:
    return isinstance(binding, tuple)


def _native[T](owner: bpy.types.Gizmo | bpy.types.GizmoGroup, member: str, action: Callable[[], T]) -> Outcome[T]:
    try:
        return Ok(action())
    except (RuntimeError, TypeError, ValueError) as error:
        return Error(Fault.of(HostReason.REFUSED, owner, error, member=member))


def _property(gizmo: bpy.types.Gizmo, member: str, value: object) -> Outcome[None]:
    return assign(gizmo, member, set(value) if isinstance(value, frozenset) else value).map_error(lambda error: Fault.of(HostReason.REFUSED, gizmo, error, member=member))


def _attach(gizmo: bpy.types.Gizmo, targets: tuple[RnaTarget, ...], context: bpy.types.Context) -> Outcome[bool]:
    def attach(key: str, setting: Descriptor, at: At) -> Outcome[bool]:
        return _native(gizmo, rna(setting.path), lambda: gizmo.target_set_prop(key, *at, index=setting.index.default_value(-1))).map(lambda _: True)

    return accumulated(resolved_at(member, context, context).bind(lambda held: held.starmap(partial(attach, key)).default_with(lambda: Ok(False))) for key, member in targets).map(all)


def _operators(gizmo: bpy.types.Gizmo, placements: tuple[tuple[str, Pairs], ...]) -> Outcome[OperatorSlots]:
    return accumulated(
        _native(gizmo, placed[0], partial(gizmo.target_set_operator, placed[0], index=index)).bind(lambda props: filled(placed, props).map(lambda _: props)) for index, placed in enumerate(placements)
    )
