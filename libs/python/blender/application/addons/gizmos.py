"""Declare gizmos over an extension's settings, Blender's operators and computed values."""

from collections.abc import Callable, Mapping, Sequence
from contextlib import nullcontext
from dataclasses import dataclass
from functools import cache, partial
from itertools import batched, pairwise, starmap
from types import MappingProxyType
from typing import Final, final, Literal, override, TYPE_CHECKING, TypeIs

import bpy
from expression import Error, NOTHING, Ok, Option, Some
import mathutils
from mathutils.geometry import intersect_point_line_segment, intersect_point_tri_2d
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.icons import Icon, icon_declarations, LayoutIcon
from rasm.addons.keymaps import Location, nesting
from rasm.addons.layout.properties import DataPath, Finder
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.modal import Press, Travel
from rasm.addons.operators.operator import Flags
from rasm.addons.registration.classes import Interface, native_class
from rasm.addons.registration.declarations import Declaration, Declarations, declared_by, Keyed
from rasm.addons.screens.areas import AreaRef, EditorArea
from rasm.addons.theme import display_color, Metrics, Shade, Theme
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.operators import OperatorFunction, OperatorValue
from rasm.datablocks.rna.conditions import Condition
from rasm.datablocks.rna.structs import rna_definition
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.names import label

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

_NATIVE_TARGETS: Final[Mapping[str, str]] = MappingProxyType({
    **dict.fromkeys(("GIZMO_GT_arrow_3d", "GIZMO_GT_dial_3d", "GIZMO_GT_move_3d"), "offset"),
    **dict.fromkeys(("GIZMO_GT_cage_2d", "GIZMO_GT_cage_3d"), "matrix"),
})
_DATA: Final = Resource[object](made=lambda _addon: nullcontext(object()), file_scoped=True)
"""Changes with each undo and file load, which free the data a drag holds."""

# --- [TYPES] ----------------------------------------------------------------------------

type Target[S] = DataPath | TargetHandler[S, float] | TargetHandler[S, tuple[float, ...]]
type Binding[S] = Callable[[Option[S]], Outcome[None]]


@final
class TargetHandler[S, V: (float, tuple[float, ...])](msgspec.Struct, frozen=True, kw_only=True):
    """Value a gizmo edits through functions of the group's state, a float or a tuple as the gizmo's target holds.

    A drag keeps the state it began with, and ends without a further write where an undo takes that state's data.
    """

    get: Callable[[S], V]
    set: Callable[[S, V], Outcome[None]]
    range: Callable[[S], tuple[float, float]] | None = None

    def bound(self, gizmo: bpy.types.Gizmo, name: str, addon: Addon, /) -> Binding[S]:
        """Returns what shows a new state on the gizmo's target."""
        held: tuple[S, V, Option[object]]
        shown: V | None = None

        def moved(changed: float | tuple[float, ...]) -> None:
            nonlocal held, shown
            if held[2] != _DATA.get(addon):
                return
            if not _like(changed, held[1]):
                addon.log.record(Fault.of(Reason.OUTSIDE, name, changed, member=type(held[1])))
                return
            held, shown = (held[0], changed, held[2]), None
            addon.log.faults(self.set(held[0], changed))

        def extent() -> tuple[float, float]:
            return (0.0, 0.0) if self.range is None else self.range(held[0])

        def show(state: Option[S]) -> Outcome[None]:
            nonlocal held, shown
            for holder in state.to_list():
                value = self.get(holder)
                held = holder, value, _DATA.get(addon)
                if shown != value:
                    shown = value
                    return bpy_call(name, gizmo.target_set_handler, name, get=lambda: held[1], set=moved, range=None if self.range is None else extent)
            return Ok(None)

        return show


class Drag(msgspec.Struct, frozen=True, kw_only=True):
    """Edit of what a drag began on. `move` follows the pointer and `cancel` puts it back."""

    move: Callable[[Travel], Outcome[None]]
    cancel: Callable[[], Outcome[None]]


class GizmoShape(Keyed, frozen=True, kw_only=True):
    """Gizmo drawn and picked by its own vertices, with named targets by length or a drag it handles itself."""

    primitive: Literal["POINTS", "LINES", "TRIS", "LINE_STRIP"]
    vertices: tuple[tuple[float, ...], ...]
    targets: Mapping[str, int] = MappingProxyType({})
    drag: Callable[[Addon, bpy.types.Context, bpy.types.Gizmo], Outcome[Option[Drag]]] | None = None

    def picked(self, matrix: mathutils.Matrix, point: mathutils.Vector, margin: float, /) -> bool:
        """Whether a region position is on the shape, or within the margin of a point or line of it."""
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
        shape, reports, start = self, addon.log, self.drag

        class Shaped(bpy.types.Gizmo):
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
                return 0 if location is not None and shape.picked(self.matrix_world, mathutils.Vector(location), margin) else -1

        class Dragged(Shaped):
            __slots__ = ("gesture",)

            gesture: tuple[Drag, Press, frozenset[Literal["PRECISE", "SNAP"]], Option[object]] | None

            @override
            def setup(self) -> None:
                self.gesture = None

            @override
            def invoke(self, context: bpy.types.Context, event: bpy.types.Event) -> Flags:
                match NOTHING if start is None else reports.to_option(start(addon, context, self)).default_value(NOTHING):
                    case Some(drag):
                        self.gesture = drag, Press.at(event), frozenset(), _DATA.get(addon)
                        status = self.modal(context, event, None)
                        if "CANCELLED" in status:
                            self.exit(context, cancel=True)
                        return status
                    case _:
                        return {"CANCELLED"}

            @override
            def modal(self, context: bpy.types.Context, event: bpy.types.Event, tweak: set[Literal["PRECISE", "SNAP"]] | None) -> Flags:
                tweaks = frozenset(tweak or ())
                match self.gesture:
                    case (_, _, _, data) if data != _DATA.get(addon):
                        self.gesture = None
                        return {"CANCELLED"}
                    case (drag, press, prior, data) if event.type in {"MOUSEMOVE", "INBETWEEN_MOUSEMOVE"} or event.value == "CLICK_DRAG" or prior != tweaks:
                        self.gesture = drag, press, tweaks, data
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

        targets = tuple({"id": target, "type": "FLOAT", "array_length": length} for target, length in self.targets.items())
        return _DATA, native_class(Shaped if start is None else Dragged, addon.name(bpy.types.Gizmo, self.key), bl_target_properties=targets)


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
    invoke_prepare: Callable[[Addon, bpy.types.Context, bpy.types.Gizmo, S, tuple[bpy.types.OperatorProperties, ...]], Outcome[None]] | None = None

    @staticmethod
    def point[T](
        target: TargetHandler[T, tuple[float, ...]],
        /,
        *,
        size: float = 0.2,
        origin: Callable[[T], tuple[float, float]] | None = None,
        style: Literal["RING_2D", "CROSS_2D"] = "RING_2D",
        snap: bool = False,
    ) -> "Gizmo[T]":
        """Returns a handle dragging a world point, or a pixel offset from the `origin` of a 2D editor."""
        world = origin is None
        return Gizmo(
            kind="GIZMO_GT_move_3d",
            matrix=lambda state: Ok(Some(mathutils.Matrix.Identity(4) if origin is None else mathutils.Matrix.Translation((*origin(state), 0.0)))),
            target=target,
            properties={"scale_basis": size, "draw_style": style, "draw_options": {"ALIGN_VIEW"} if world else set(), "use_snap": world and snap, "use_draw_modal": True},
        )

    @staticmethod
    def transforms[T](
        frame: Callable[[T], Outcome[Option[mathutils.Matrix]]], /, *, size: float = 1.0, move_length: float = 1.25, scale_length: float = 0.65, opacity: float = 0.65
    ) -> "tuple[Gizmo[T], ...]":
        """Returns handles that move, rotate and scale the selection along the axes of a world-space frame."""
        directions = ("X", "Y", "Z")

        def handle(axis: int, kind: str, operator: OperatorFunction, settings: Mapping[str, OperatorValue], style: Mapping[str, object]) -> Gizmo[T]:
            along = tuple(direction == directions[axis] for direction in directions)
            facing = mathutils.Vector(tuple(map(float, along))).to_track_quat("Z", "Y")

            def colors(ui: bpy.types.ThemeUserInterface) -> tuple[Shade, Shade]:
                color = (ui.axis_x, ui.axis_y, ui.axis_z)[axis]
                return (*display_color(color)[:3], opacity), color

            def oriented(matrix: mathutils.Matrix) -> mathutils.Matrix:
                return mathutils.Matrix.LocRotScale(matrix.translation.to_tuple(), matrix.to_quaternion() @ facing, None)

            def prepare(_addon: Addon, _context: bpy.types.Context, _gizmo: bpy.types.Gizmo, state: T, operators: tuple[bpy.types.OperatorProperties, ...]) -> Outcome[None]:
                native = operators[0]

                def configured(matrix: mathutils.Matrix) -> Outcome[None]:
                    center = {"center_override": matrix.translation} if "center_override" in rna_definition(native).properties else {}
                    return _assigned(native, {"orient_matrix": matrix.to_quaternion().to_matrix(), **center})

                return frame(state).bind(lambda held: held.map(configured).default_value(Ok(None)))

            return Gizmo(
                kind=kind,
                matrix=lambda state: frame(state).map(lambda held: held.map(oriented)),
                target=(OperatorCall(operator, {"constraint_axis": along, "release_confirm": True, **settings}),),
                properties={"scale_basis": size, "use_draw_modal": True, "use_tooltip": True, **style},
                colors=colors,
                invoke_prepare=prepare,
            )

        return tuple(
            handle(axis, kind, operator, settings, style)
            for axis, direction in enumerate(directions)
            for kind, operator, settings, style in (
                ("GIZMO_GT_arrow_3d", bpy.ops.transform.translate, {}, {"length": move_length}),
                ("GIZMO_GT_dial_3d", bpy.ops.transform.rotate, {"orient_axis": direction}, {}),
                ("GIZMO_GT_arrow_3d", bpy.ops.transform.resize, {}, {"length": scale_length, "draw_style": "BOX"}),
            )
        )


class GizmoGroup[S](Keyed, frozen=True, kw_only=True):
    """Gizmos of one editor region over a state read each redraw.

    `highlighted` hears from the main loop which of the gizmos the pointer came to in a region, by its place, and none once it left them.
    """

    space: "rna_enums.SpaceTypeItems"
    gizmos: tuple[Gizmo[S], ...]
    read: Callable[[Addon, bpy.types.Context], Outcome[Option[S]]]
    region: "rna_enums.RegionTypeItems" = "WINDOW"
    condition: Condition | None = None
    keymap: str | None = None
    highlighted: Callable[[Addon, AreaRef, int | None], Outcome[None]] | None = None
    options: frozenset[Literal["3D", "SCALE", "DEPTH_3D", "SELECT", "PERSISTENT", "SHOW_MODAL_ALL", "EXCLUDE_MODAL", "TOOL_INIT", "TOOL_FALLBACK_KEYMAP", "VR_REDRAWS"]] = frozenset({"PERSISTENT"})

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Icons, shapes, settings and operators the gizmos reach."""
        reached = (
            held
            for gizmo in self.gizmos
            for held in (
                *icon_declarations(gizmo.icon),
                gizmo.kind,
                *(gizmo.target if isinstance(gizmo.target, tuple) else gizmo.target.values() if isinstance(gizmo.target, Mapping) else (gizmo.target,)),
            )
        )
        return (_DATA, *declared_by(reached))

    def declarations(self, addon: Addon, /) -> Outcome[Declarations]:
        """Acquires the group class."""
        location: Outcome[Location | None] = Ok(None) if self.keymap is None else nesting(self.keymap).map(lambda found: found[0])
        return location.map(lambda keymap: (Interface(lambda: accumulated(_builder(gizmo, addon) for gizmo in self.gizmos).map(partial(self._class, addon, keymap))),))

    def _class(self, addon: Addon, keymap: Location | None, builders: "tuple[Callable[[bpy.types.GizmoGroup], Option[_LiveGizmo[S]]], ...]", /) -> tuple[type[bpy.types.GizmoGroup]]:
        group = self

        def read(context: bpy.types.Context) -> Option[S]:
            return addon.log.to_option(group.read(addon, context)).default_value(NOTHING)

        class Drawn(bpy.types.GizmoGroup):
            _live: dict[int, tuple[int, _LiveGizmo[S]]]
            _lit: int | None

            @override
            def setup(self, context: bpy.types.Context) -> None:
                self._live = {held.gizmo.as_pointer(): (place, held) for place, build in enumerate(builders) for held in build(self).to_list()}
                self._lit = None

            @override
            def refresh(self, context: bpy.types.Context) -> None:
                for _, held in self._live.values():
                    held.attach(addon, context)

            @override
            def draw_prepare(self, context: bpy.types.Context) -> None:
                metrics, state = Metrics.read(context), read(context)
                theme = Theme(space=group.space, region=group.region, preferences=metrics.preferences)
                for _, held in self._live.values():
                    held.draw(addon, theme, metrics.theme.user_interface, state)
                if group.highlighted is not None:
                    self._told(context, group.highlighted)

            def _told(self, context: bpy.types.Context, hears: Callable[[Addon, AreaRef, int | None], Outcome[None]]) -> None:
                """Passes a change of the highlight on once the drawing is over, as nothing drawn now can redraw a region."""
                lit = next((place for place, held in self._live.values() if held.gizmo.is_highlight and not held.gizmo.hide), None)
                if lit == self._lit:
                    return
                self._lit = lit

                def told(at: AreaRef) -> Outcome[float | None]:
                    return hears(addon, at, lit).map(lambda _: None)

                for ref in EditorArea.current(context).to_option().bind(lambda at: at.region_ref).to_list():
                    addon.scheduler.repeat(partial(told, ref), persistent=False)

            @override
            def invoke_prepare(self, context: bpy.types.Context, gizmo: bpy.types.Gizmo) -> None:
                if (entry := self._live.get(gizmo.as_pointer())) is not None:
                    entry[1].invoked(addon, context, read(context))

        native = native_class(
            Drawn,
            addon.name(bpy.types.GizmoGroup, self.key),
            self.condition,
            bl_label=label(self.key),
            bl_space_type=self.space,
            bl_region_type=self.region,
            bl_options=set(self.options),
            setup_keymap=None if keymap is None else classmethod(lambda _cls, config: config.keymaps.new(keymap[0], space_type=keymap[1], region_type=keymap[2])),
        )
        return (native,)


@dataclass(slots=True, kw_only=True)
class _LiveGizmo[S]:
    gizmo: bpy.types.Gizmo
    model: Gizmo[S]
    paths: tuple[tuple[str, Finder], ...]
    computed: tuple[Binding[S], ...]
    operators: tuple[bpy.types.OperatorProperties, ...]
    icon: LayoutIcon
    attached: bool = True

    def attach(self, addon: Addon, context: bpy.types.Context) -> None:
        """Points the targets at the data they edit now, during a drag as well, as an undo gives it another place in memory."""

        def bound(name: str, find: Finder) -> Outcome[bool]:
            match find(context, context):
                case Some((descriptor, owner)):
                    index = descriptor.array_index.default_value(-1)
                    return bpy_call(self.gizmo, self.gizmo.target_set_prop, name, owner, descriptor.prop.identifier, index=index).map(lambda _: True)
                case _:
                    return Ok(False)

        if self.paths:
            self.attached = addon.log.to_option(accumulated(starmap(bound, self.paths))).map(all).default_value(value=False)

    def position(self, addon: Addon, state: Option[S]) -> None:
        gizmo = self.gizmo
        if gizmo.is_modal and (self.paths or self.computed):
            return
        matrix = state.bind(lambda held: addon.log.to_option(self.model.matrix(held)).default_value(NOTHING)) if self.attached else NOTHING
        ready = matrix.is_some() and addon.log.to_option(accumulated(show(state) for show in self.computed)).is_some()
        gizmo.hide = not ready
        for placed in matrix.to_list() if ready else ():
            gizmo.matrix_basis = placed

    def draw(self, addon: Addon, theme: Theme, ui: bpy.types.ThemeUserInterface, state: Option[S]) -> None:
        self.position(addon, state)
        gizmo = self.gizmo
        if not gizmo.hide:
            color, highlight = map(display_color, self.model.colors(ui))
            gizmo.color, gizmo.alpha = color[:3], color[3]
            gizmo.color_highlight, gizmo.alpha_highlight = highlight[:3], highlight[3]
            if self.icon.value is not None:
                addon.log.faults(_assigned(gizmo, {"icon_value": self.icon.value(theme.text_hi if gizmo.is_highlight else theme.text)}))

    def invoked(self, addon: Addon, context: bpy.types.Context, state: Option[S]) -> None:
        self.attach(addon, context)
        self.position(addon, state)
        if (prepare := self.model.invoke_prepare) is not None:
            for held in state.to_list():
                addon.log.faults(prepare(addon, context, self.gizmo, held, self.operators))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _builder[S](model: Gizmo[S], addon: Addon) -> Outcome[Callable[[bpy.types.GizmoGroup], Option[_LiveGizmo[S]]]]:
    match model.kind:
        case GizmoShape(key=key, targets=lengths, drag=drag):
            kind, names, dragged = addon.name(bpy.types.Gizmo, key), tuple(lengths), drag is not None
        case str(kind):
            names, dragged = (_NATIVE_TARGETS[kind],) if kind in _NATIVE_TARGETS else (), False

    target = model.target
    targets: Mapping[str, Target[S]] = {}
    calls = ()
    if _runs_operators(target):
        calls = tuple(call.resolved(addon) for call in target)
    elif isinstance(target, DataPath | TargetHandler):
        if len(names) != 1:
            return Error(Fault.of(Reason.ABSENT, kind, member="single target"))
        targets = {names[0]: target}
    else:
        targets = target

    def built(paths: tuple[tuple[str, Finder], ...], icon: LayoutIcon, owner: bpy.types.GizmoGroup) -> Option[_LiveGizmo[S]]:
        def live(gizmo: bpy.types.Gizmo) -> Option[_LiveGizmo[S]]:
            operators = accumulated(
                bpy_call(call.idname, gizmo.target_set_operator, call.idname, index=index).bind(lambda properties, call=call: call.written(properties).map(lambda _: properties))
                for index, call in enumerate(calls)
            )
            computed = tuple(held.bound(gizmo, name, addon) for name, held in targets.items() if not isinstance(held, DataPath))
            ready = combined(operators, _assigned(gizmo, {"use_undo": bool(targets) or dragged, **model.properties})).map(
                lambda held, _: _LiveGizmo(gizmo=gizmo, model=model, paths=paths, computed=computed, operators=held, icon=icon)
            )
            if ready.is_error():
                owner.gizmos.remove(gizmo)
            return addon.log.to_option(ready)

        return addon.log.to_option(bpy_call(kind, owner.gizmos.new, kind)).bind(live)

    paths = accumulated(held.finder(addon).map(lambda find, name=name: (name, find)) for name, held in targets.items() if isinstance(held, DataPath))
    return combined(paths, LayoutIcon.of(addon, model.icon)).map(partial(partial, built))


def _like[V: (float, tuple[float, ...])](value: float | tuple[float, ...], sample: V, /) -> TypeIs[V]:
    return isinstance(value, tuple) == isinstance(sample, tuple)


def _runs_operators[S](target: Target[S] | Mapping[str, Target[S]] | tuple[OperatorCall, ...], /) -> TypeIs[tuple[OperatorCall, ...]]:
    return isinstance(target, tuple)


def _assigned(struct: bpy.types.Gizmo | bpy.types.OperatorProperties, members: Mapping[str, object], /) -> Outcome[None]:
    return accumulated(bpy_call(struct, setattr, struct, member, set(value) if isinstance(value, frozenset) else value) for member, value in members.items()).map(lambda _: None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Drag", "Gizmo", "GizmoGroup", "GizmoShape", "TargetHandler"]
