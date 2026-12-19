"""Gizmo groups an extension registers, installing `target_set_handler` once in `setup()` without per-redraw rebinding."""

from collections.abc import Callable, Generator, Mapping, Sequence
from contextlib import contextmanager, ExitStack
from functools import cache, partial
from itertools import batched, pairwise
from types import MappingProxyType
from typing import Final, final, Literal, override, Self, TYPE_CHECKING, TypeIs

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
from ...commands.native import dotted, Operation
from ...commands.placements import filled, Pairs, Placement
from ...data.lifecycle.acquisitions import Classes, Tier
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import acquired_rows, Acquisitions, Declaration
from ...data.rna.conditions import Condition, satisfied
from ...data.rna.descriptors import assign
from ...data.rna.paths import rna, rna_definition, Struct
from ...errors import HostReason
from ..layout.members import Member, resolved_at, ResolvedMember
from ..resources.icons import Icon, Icons, IconValue
from ..resources.theme import display_color, Metrics, Shade, Theme

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type TargetValue = float | tuple[float, ...]
type HandleInstall[S] = Callable[[str, Callable[[], Option[S]], bpy.types.Gizmo], Outcome[None]]
type BoundTarget[S] = tuple[str, Member[type[Struct]] | ResolvedMember] | tuple[str, HandleInstall[S]] | partial[Outcome[None]]


# --- [CONSTANTS] ------------------------------------------------------------------------


TARGETS: Final[Mapping[str, tuple[str, TargetValue]]] = MappingProxyType({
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

        def written(context: bpy.types.Context, value: TargetValue) -> Outcome[None]:
            match value:
                case tuple():
                    return write(context, value)
                case _:
                    return Error(Fault.of(Reason.OUTSIDE, value, member="array target"))

        return cls(get=read, set=written, fallback=fallback, range=limits)

    @classmethod
    def scalar(
        cls, *, read: Callable[[S], float], write: Callable[[bpy.types.Context, float], Outcome[None]], fallback: Option[float] = NOTHING, limits: Option[Callable[[S], tuple[float, float]]] = NOTHING
    ) -> Self:
        """Binds a Blender scalar target to a float setter."""

        def written(context: bpy.types.Context, value: TargetValue) -> Outcome[None]:
            match value:
                case tuple():
                    return Error(Fault.of(Reason.OUTSIDE, value, member="scalar target"))
                case scalar:
                    return write(context, scalar)

        return cls(get=read, set=written, fallback=fallback, range=limits)

    def installer(self, identity: Identity, default: TargetValue) -> HandleInstall[S]:
        """Builds a one-time `setup()` installer binding `target_set_handler` against a mutable state reader."""

        def install(key: str, read_state: Callable[[], Option[S]], gizmo: bpy.types.Gizmo) -> Outcome[None]:
            def getter() -> TargetValue:
                match read_state(), self.fallback:
                    case Some(state), _:
                        return self.get(state)
                    case _, Some(value):
                        return value
                    case _:
                        return default

            def setter(value: TargetValue) -> None:
                identity.telemetry.faulted(self.set(bpy.context, value))

            def ranger() -> tuple[float, float]:
                match read_state(), self.range:
                    case Some(state), Some(extent):
                        return extent(state)
                    case _:
                        return (0.0, 0.0)

            try:
                gizmo.target_set_handler(key, get=getter, set=setter, range=ranger if self.range.is_some() else None)
            except (TypeError, ValueError, RuntimeError) as error:
                return Error(Fault.of(HostReason.REFUSED, gizmo, error, member=key))
            return Ok(None)

        return install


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
        reports, targets, drags = identity.telemetry, self.targets, self.drag
        name = identity.name(bpy.types.Gizmo, self.key)

        class Shaped(bpy.types.Gizmo):
            bl_idname = name
            bl_target_properties = tuple({"id": target, "type": "FLOAT", "array_length": length} for target, length in targets.items())

            @override
            def draw(self, context: bpy.types.Context) -> None:
                self.draw_custom_shape(batch())

            @override
            def draw_select(self, context: bpy.types.Context, select_id: int | None = 0) -> None:
                self.draw_custom_shape(batch(), select_id=select_id)

            @override
            def test_select(self, context: bpy.types.Context, location: Sequence[int] | None) -> int:
                metrics = Metrics.read(context)
                margin = max(self.line_width / 2, 3 * metrics.scale)
                return 0 if location is not None and geometry._picked(self.matrix_world, mathutils.Vector(location), margin) else -1

        class Dragged(Shaped):
            __slots__ = ("drag", "press", "tweaks")

            drag: Drag
            press: Press
            tweaks: frozenset[Literal["PRECISE", "SNAP"]]

            @override
            def invoke(self, context: bpy.types.Context, event: bpy.types.Event) -> set["rna_enums.OperatorReturnItems"]:
                match drags.bind(lambda start: reports.settled(start(self, context)).bind(lambda ready: ready)):
                    case Some(drag):
                        self.drag, self.press, self.tweaks = drag, Press.at(event), frozenset()
                        return {"RUNNING_MODAL"}
                    case _:
                        return {"CANCELLED"}

            @override
            def modal(self, context: bpy.types.Context, event: bpy.types.Event, tweak: set[Literal["PRECISE", "SNAP"]] | None) -> set["rna_enums.OperatorReturnItems"]:
                tweaks = frozenset(tweak or ())
                match event.type == "MOUSEMOVE" or self.tweaks != tweaks:
                    case True:
                        self.tweaks = tweaks
                        result = self.drag.move(self.press.travel(event, snapped="SNAP" in tweaks, precise="PRECISE" in tweaks))
                        return {"RUNNING_MODAL"} if reports.settled(result).is_some() else {"CANCELLED"}
                    case False:
                        return {"RUNNING_MODAL"}

            @override
            def exit(self, context: bpy.types.Context, cancel: bool | None) -> None:
                match getattr(self, "drag", None), cancel:
                    case Drag() as finished, aborted:
                        del self.drag
                        seq.iter(lambda callback: reports.faulted(callback()))((finished.cancel,) if aborted is True else ())
                    case _:
                        pass

        geometry = self
        return (Dragged if drags.is_some() else Shaped,)


class Gizmo[S = bpy.types.Context](msgspec.Struct, frozen=True, kw_only=True):
    """Gizmo of a stock type or custom shape placed each redraw, bound to a member, a target handler, or operators."""

    kind: str | Shape
    place: Callable[[S], Outcome[Option[mathutils.Matrix]]]
    bind: Member | TargetHandler[S] | tuple[Placement, ...] = ()
    properties: Mapping[str, object] = MappingProxyType({})
    icon: Option[Icon] = NOTHING
    role: Callable[[bpy.types.ThemeUserInterface], tuple[Shade, Shade]] = lambda ui: ((*display_color(ui.gizmo_primary)[:3], 0.5), ui.gizmo_hi)
    prepare: Option[Callable[[bpy.types.Context, bpy.types.Gizmo, S], Outcome[None]]] = NOTHING

    def bound(self, identity: Identity) -> Outcome[BoundTarget[S]]:
        """Resolves the binding into a member with its target name or a one-time handler/operator installer."""

        def target() -> Outcome[tuple[str, TargetValue]]:
            custom = ((key, 0.0 if length == 1 else (0.0,) * length) for key, length in self.kind.targets.items()) if isinstance(self.kind, Shape) else ()
            return option.of_optional(next(iter(custom), None) if isinstance(self.kind, Shape) else TARGETS.get(self.kind)).to_result_with(lambda: Fault.of(Reason.ABSENT, self.kind, member="target"))

        match self.bind:
            case Member() as member:
                return paired(target().map(lambda entry: entry[0]), member.located(identity).bind(lambda found: found.bound()))
            case TargetHandler() as binding:
                return target().map(lambda entry: (entry[0], binding.installer(identity, entry[1])))
            case tuple(placements):
                return Ok(partial(operated, tuple(placement.resolved(identity) for placement in placements)))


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
        return tuple(held for part in self.gizmos for held in (*Icons.declarations(part.icon), *acquired_rows(part.bind if isinstance(part.bind, tuple) else (part.bind,))))

    def acquisitions(self, identity: Identity) -> Outcome[Acquisitions]:
        """Returns each custom shape, then the group class built when the interface tier opens and its icons resolve."""
        bound = accumulated(part.bound(identity) for part in self.gizmos)
        located = self.keymap.map(lambda name: nesting(name).map(lambda found: Some(found[0]))).default_value(Ok(NOTHING))
        shapes = tuple(part.kind for part in self.gizmos if isinstance(part.kind, Shape))
        return combined(lambda bound, located: (*shapes, (Tier.INTERFACE, Classes(build=partial(grouped, self, identity, bound, located)))), bound, located)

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

        def prepare(_context: bpy.types.Context, gizmo: bpy.types.Gizmo, snapshot: S) -> Outcome[None]:
            def configure(matrix: mathutils.Matrix) -> Outcome[None]:
                native = gizmo.target_set_operator(dotted(operator))
                return accumulated(
                    assign(native, member, value).map_error(lambda error: Fault.of(HostReason.REFUSED, operator, error, member=member))
                    for member, value in (
                        *placement.values.items(),
                        ("orient_matrix", matrix.to_quaternion().to_matrix()),
                        *((("center_override", matrix.translation),) if "center_override" in rna_definition(native).properties else ()),
                    )
                ).map(lambda _: None)

            return frame(snapshot).bind(lambda held: held.map(configure).default_value(Ok(None)))

        return Gizmo(
            kind=kind,
            place=placed,
            bind=(placement,),
            properties={"scale_basis": size, "use_draw_modal": True, **style},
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


def grouped[S](group: GizmoGroup[S], identity: Identity, bound: tuple[BoundTarget[S], ...], keymap: Option[Location]) -> Outcome[tuple[type[bpy.types.GizmoGroup]]]:
    """Builds the group class installing `target_set_handler` once in `setup()` and refreshing only its state cell in `draw_prepare()`."""
    reports, parts, name = identity.telemetry, group.gizmos, identity.name(bpy.types.GizmoGroup, group.key)
    kinds = tuple(identity.name(bpy.types.Gizmo, part.kind.key) if isinstance(part.kind, Shape) else part.kind for part in parts)
    members = tuple(binding if property_target(binding) else None for binding in bound)

    def poll(_cls: type[bpy.types.GizmoGroup], context: bpy.types.Context) -> bool:
        return satisfied(group.condition, context) and reports.settled(accumulated(resolved_at(held[1], context, context) for held in members if held is not None)).map(
            lambda found: all(present.is_some() for present in found)
        ).default_value(value=False)

    def refresh(owner: bpy.types.GizmoGroup, context: bpy.types.Context) -> None:
        reports.faulted(
            accumulated(
                resolved_at(member, context, context).bind(
                    lambda found: found.starmap(
                        lambda setting, at: catch(gizmo.target_set_prop, exception=RuntimeError)(key, *at, index=setting.index.default_value(-1)).map_error(
                            partial(Fault.of, HostReason.REFUSED, rna(setting.path))
                        )
                    ).default_value(Ok(None))
                )
                for gizmo, held in zip(owner.gizmos, members)
                if held is not None
                for key, member in (held,)
            )
        )

    def invoke_prepare(owner: bpy.types.GizmoGroup, context: bpy.types.Context, gizmo: bpy.types.Gizmo) -> None:
        callbacks = (prepare for held, part in zip(owner.gizmos, parts) if held == gizmo for prepare in part.prepare.to_list())
        seq.iter(lambda prepare: reports.faulted(group.read(context).bind(lambda state: state.map(lambda snapshot: prepare(context, gizmo, snapshot)).default_value(Ok(None)))))(callbacks)

    def classed(icons: tuple[Option[IconValue], ...]) -> tuple[type[bpy.types.GizmoGroup]]:
        class StateGroup(bpy.types.GizmoGroup):
            state_cell: list[Option[S]]

        def setup(owner: StateGroup, context: bpy.types.Context) -> None:
            cell = [reports.settled(group.read(context)).default_value(NOTHING)]
            owner.state_cell = cell
            text = Theme(space=group.space, region=group.region, preferences=Metrics.read().preferences).text
            made = tuple(owner.gizmos.new(kind) for kind in kinds)
            written = accumulated(
                gizmo_property(gizmo, member, value)
                for gizmo, part, icon in zip(made, parts, icons)
                for member, value in (
                    ("use_undo", isinstance(part.bind, Member | TargetHandler) or (isinstance(part.kind, Shape) and part.kind.drag.is_some())),
                    *(("icon_value", value(text)) for value in icon.to_list()),
                    *part.properties.items(),
                )
            )
            attached = accumulated(binding(gizmo, context) for gizmo, binding in zip(made, bound) if isinstance(binding, partial))
            handlers = accumulated(binding[1](binding[0], lambda: cell[0], gizmo) for gizmo, binding in zip(made, bound) if isinstance(binding, tuple) and not property_target(binding))
            reports.faulted(paired(written, attached, handlers))

        def draw_prepare(owner: StateGroup, context: bpy.types.Context) -> None:
            cell = owner.state_cell
            preferences = Metrics.read().preferences
            ui, theme = preferences.themes[0].user_interface, Theme(space=group.space, region=group.region, preferences=preferences)

            def refreshed(snapshot: S, entry: tuple[bpy.types.Gizmo, Gizmo[S], Option[IconValue]]) -> None:
                gizmo, part, icon = entry
                (red, green, blue, alpha), (lit_red, lit_green, lit_blue, lit_alpha) = map(display_color, part.role(ui))
                gizmo.color, gizmo.alpha = (red, green, blue), alpha
                gizmo.color_highlight, gizmo.alpha_highlight = (lit_red, lit_green, lit_blue), lit_alpha
                placed = reports.settled(part.place(snapshot)).default_value(NOTHING)
                gizmo.hide = placed.is_none()
                seq.iter(lambda matrix: setattr(gizmo, "matrix_basis", matrix))(placed.to_list())
                seq.iter(lambda value: reports.faulted(gizmo_property(gizmo, "icon_value", value(theme.text_hi if gizmo.is_highlight else theme.text))))(icon.to_list())

            current = reports.settled(group.read(context)).default_value(NOTHING)
            cell[0] = current
            match current:
                case Some(snapshot):
                    seq.iter(partial(refreshed, snapshot))(zip(owner.gizmos, parts, icons))
                case _:
                    seq.iter(lambda gizmo: setattr(gizmo, "hide", True))(owner.gizmos)

        native = {
            "bl_idname": name,
            "bl_label": label(group.key),
            "bl_space_type": group.space,
            "bl_region_type": group.region,
            "bl_options": set(group.options),
            "poll": classmethod(poll),
            "setup": setup,
            "refresh": refresh,
            "draw_prepare": draw_prepare,
            **({"invoke_prepare": invoke_prepare} if any(part.prepare.is_some() for part in parts) else {}),
            **keymap.map(lambda location: {"setup_keymap": classmethod(lambda _cls, keyconfig: keyconfig.keymaps.new(location[0], space_type=location[1], region_type=location[2]))}).default_value({}),
        }
        return (type(name, (StateGroup,), native),)

    return accumulated(Icons.value(identity, part.icon) for part in parts).map(classed)


# --- [TARGETS]


def property_target[S](binding: BoundTarget[S], /) -> TypeIs[tuple[str, Member[type[Struct]] | ResolvedMember]]:
    """Narrows a bound target to an RNA property binding."""
    return isinstance(binding, tuple) and isinstance(binding[1], Member | ResolvedMember)


def gizmo_property(gizmo: bpy.types.Gizmo, member: str, value: object) -> Outcome[None]:
    """Writes a native gizmo property with its Blender enum set form."""
    return assign(gizmo, member, set(value) if isinstance(value, frozenset) else value).map_error(lambda error: Fault.of(HostReason.REFUSED, gizmo, error, member=member))


def operated(placed: tuple[tuple[str, Pairs], ...], gizmo: bpy.types.Gizmo, _context: bpy.types.Context) -> Outcome[None]:
    """Sets one operator per highlighted part in placement order and fills its properties."""
    return accumulated(filled(each, gizmo.target_set_operator(each[0], index=index)) for index, each in enumerate(placed)).map(lambda _: None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Drag", "Gizmo", "GizmoGroup", "Shape", "TargetHandler", "point_handle", "transform_handles"]
