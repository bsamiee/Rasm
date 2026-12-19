"""Gizmo groups an extension registers, installing `target_set_handler` once in `setup()` without per-redraw rebinding."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager, ExitStack
from functools import cache, partial
from types import MappingProxyType
from typing import Final, final, Literal, override, TYPE_CHECKING, TypeIs

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import mathutils
import msgspec

from rasm.records import accumulated, combined, Fault, label, Outcome, paired, Reason

from ...commands.keymaps import Location, nesting
from ...commands.modal import Press, Travel
from ...commands.operators import filled, Pairs, Placement
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import acquired_rows, Acquisitions, Classes, Declaration, Tier
from ...data.rna.conditions import Condition, satisfied
from ...data.rna.descriptors import assign
from ...data.rna.paths import rna, Struct
from ...errors import HostReason
from ..layout.members import Member, resolved_at, ResolvedMember
from ..resources.icons import Icon, Icons, IconValue
from ..resources.theme import display_color, Metrics, Shade, Theme

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type TargetValue = float | tuple[float, ...]
type HandleInstall[S] = Callable[[str, Callable[[], Option[S]], bpy.types.Gizmo], None]
type BoundTarget[S] = tuple[str, Member[type[Struct]] | ResolvedMember] | tuple[str, HandleInstall[S]] | partial[Outcome[None]]

# --- [CONSTANTS] ------------------------------------------------------------------------

TARGETS: Final[Mapping[str, str]] = MappingProxyType({
    "GIZMO_GT_arrow_3d": "offset",
    "GIZMO_GT_dial_3d": "offset",
    "GIZMO_GT_move_3d": "offset",
    "GIZMO_GT_cage_2d": "matrix",
    "GIZMO_GT_cage_3d": "matrix",
})

# --- [MODELS] ---------------------------------------------------------------------------


@final
class TargetHandler[V, S = bpy.types.Context](msgspec.Struct, frozen=True, kw_only=True):
    """Gizmo target installed once in `setup()` reading the latest draw state cell and writing through live context."""

    get: Callable[[S], V]
    set: Callable[[bpy.types.Context, V], Outcome[None]]
    range: Option[Callable[[S], tuple[float, float]]] = NOTHING
    fallback: Option[V] = NOTHING

    def installer(self, identity: Identity) -> HandleInstall[S]:
        """Builds a one-time `setup()` installer binding `target_set_handler` against a mutable state reader."""
        write = identity.telemetry.reported(self.set)

        def install(key: str, read_state: Callable[[], Option[S]], gizmo: bpy.types.Gizmo) -> None:
            def getter() -> object:
                match read_state():
                    case Some(state):
                        return self.get(state)
                    case _:
                        return self.fallback.default_value(0.0)

            def setter(value: V) -> None:
                write(bpy.context, value)

            def ranger() -> tuple[float, float]:
                match read_state(), self.range:
                    case Some(state), Some(extent):
                        return extent(state)
                    case _:
                        return (0.0, 0.0)

            set_target_handler(gizmo, key, getter, setter, ranger if self.range.is_some() else None)

        return install


class Shape(msgspec.Struct, frozen=True, kw_only=True):
    """Custom gizmo type drawn and selected through one fixed shape, its float targets restored on cancel."""

    key: Key
    primitive: Literal["POINTS", "LINES", "TRIS", "LINE_STRIP"]
    vertices: tuple[tuple[float, ...], ...]
    targets: Mapping[str, int] = MappingProxyType({})
    drag: Option[Callable[[bpy.types.Gizmo, bpy.types.Context, tuple[tuple[str, TargetValue], ...], Travel], Outcome[None]]] = NOTHING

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

        class Dragged(Shaped):
            __slots__ = ("initial", "press")

            @override
            def invoke(self, context: bpy.types.Context, event: bpy.types.Event) -> set["rna_enums.OperatorReturnItems"]:
                self.press = Press(x=event.mouse_x, y=event.mouse_y, threshold=0)
                self.initial = tuple((target, self.target_get_value(target)) for target in targets if self.target_is_valid(target))
                return {"RUNNING_MODAL"}

            @override
            def modal(self, context: bpy.types.Context, event: bpy.types.Event, tweak: set[Literal["PRECISE", "SNAP"]] | None) -> set["rna_enums.OperatorReturnItems"]:
                tweaks = tweak or frozenset[str]()
                seq.iter(lambda drag: reports.faulted(drag(self, context, self.initial, self.press.travel(event, snapped="SNAP" in tweaks, precise="PRECISE" in tweaks))))(drags.to_list())
                return {"RUNNING_MODAL"}

            @override
            def exit(self, context: bpy.types.Context, cancel: bool | None) -> None:
                if cancel is True:
                    seq.iter(lambda pair: set_target_value(self, pair[0], pair[1]))(self.initial)

        return (Dragged if drags.is_some() else Shaped,)


class Gizmo[S = bpy.types.Context](msgspec.Struct, frozen=True, kw_only=True):
    """Gizmo of a stock type or custom shape placed each redraw, bound to a member, a target handler, or operators."""

    kind: str | Shape
    place: Callable[[S], Outcome[Option[mathutils.Matrix]]]
    bind: Member | TargetHandler[float, S] | TargetHandler[tuple[float, ...], S] | tuple[Placement, ...] = ()
    properties: Mapping[str, object] = MappingProxyType({})
    icon: Option[Icon] = NOTHING
    role: Callable[[bpy.types.ThemeUserInterface], tuple[Shade, Shade]] = lambda ui: ((*display_color(ui.gizmo_primary)[:3], 0.5), ui.gizmo_hi)
    prepare: Option[Callable[[bpy.types.Context, bpy.types.Gizmo], Outcome[None]]] = NOTHING

    def bound(self, identity: Identity) -> Outcome[BoundTarget[S]]:
        """Resolves the binding into a member with its target name or a one-time handler/operator installer."""

        def named() -> Outcome[str]:
            return option.of_optional(next(iter(self.kind.targets), None) if isinstance(self.kind, Shape) else TARGETS.get(self.kind)).to_result_with(
                lambda: Fault.of(Reason.ABSENT, self.kind, member="target")
            )

        match self.bind:
            case Member() as member:
                return paired(named(), member.located(identity).bind(lambda found: found.bound()))
            case binding:
                return (
                    Ok(partial(operated, tuple(placement.resolved(identity) for placement in binding))) if isinstance(binding, tuple) else named().map(lambda key: (key, binding.installer(identity)))
                )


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
        seq.iter(lambda prepare: reports.faulted(prepare(context, gizmo)))(callbacks)

    def classed(icons: tuple[Option[IconValue], ...]) -> tuple[type[bpy.types.GizmoGroup]]:
        class StateGroup(bpy.types.GizmoGroup):
            state_cell: list[Option[S]]

        def setup(owner: StateGroup, context: bpy.types.Context) -> None:
            cell: list[Option[S]] = [NOTHING]
            owner.state_cell = cell
            text = Theme(space=group.space, region=group.region, preferences=Metrics.read().preferences).text
            made = tuple((owner.gizmos.new(kind), kind, part) for kind, part in zip(kinds, parts))
            written = accumulated(
                assign(gizmo, member, value).map_error(partial(Fault.of, HostReason.REFUSED, f"{kind}.{member}"))
                for at, ((gizmo, kind, part), icon) in enumerate(zip(made, icons))
                for member, value in (("use_undo", isinstance(part.bind, Member | TargetHandler)), *(("icon_value", value((name, at), text)) for value in icon.to_list()), *part.properties.items())
            )
            attached = accumulated(binding(gizmo, context) for (gizmo, _, _), binding in zip(made, bound) if isinstance(binding, partial))
            seq.iter(lambda entry: entry[1][1](entry[1][0], lambda: cell[0], entry[0]))(
                (gizmo, binding) for (gizmo, _, _), binding in zip(made, bound) if isinstance(binding, tuple) and not property_target(binding)
            )
            reports.faulted(paired(written, attached))

        def draw_prepare(owner: StateGroup, context: bpy.types.Context) -> None:
            cell = owner.state_cell
            preferences = Metrics.read().preferences
            ui, theme = preferences.themes[0].user_interface, Theme(space=group.space, region=group.region, preferences=preferences)

            def refreshed(snapshot: S, entry: tuple[int, tuple[bpy.types.Gizmo, Gizmo[S], Option[IconValue]]]) -> None:
                at, (gizmo, part, icon) = entry
                (red, green, blue, alpha), (lit_red, lit_green, lit_blue, lit_alpha) = map(display_color, part.role(ui))
                gizmo.color, gizmo.alpha = (red, green, blue), alpha
                gizmo.color_highlight, gizmo.alpha_highlight = (lit_red, lit_green, lit_blue), lit_alpha
                placed = reports.settled(part.place(snapshot)).default_value(NOTHING)
                gizmo.hide = placed.is_none()
                seq.iter(lambda matrix: setattr(gizmo, "matrix_basis", matrix))(placed.to_list())
                seq.iter(lambda value: value((name, at), theme.text_hi if gizmo.is_highlight else theme.text))(icon.to_list())

            current = reports.settled(group.read(context)).default_value(NOTHING)
            cell[0] = current
            match current:
                case Some(snapshot):
                    seq.iter(partial(refreshed, snapshot))(enumerate(zip(owner.gizmos, parts, icons)))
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


def operated(placed: tuple[tuple[str, Pairs], ...], gizmo: bpy.types.Gizmo, _context: bpy.types.Context) -> Outcome[None]:
    """Sets one operator per highlighted part in placement order and fills its properties."""
    return accumulated(filled(each, gizmo.target_set_operator(each[0], index=index)) for index, each in enumerate(placed)).map(lambda _: None)


def set_target_value(gizmo: bpy.types.Gizmo, target: str, value: TargetValue) -> None:
    """Writes a gizmo target value via `Gizmo.target_set_value(target, value)` (stub omits second `value` parameter)."""
    gizmo.target_set_value(target, value)  # ty: ignore[too-many-positional-arguments]


def set_target_handler(gizmo: bpy.types.Gizmo, target: str, getter: Callable[[], object], setter: Callable[..., None], ranger: Callable[[], tuple[float, float]] | None) -> None:
    """Installs a gizmo target handler via `Gizmo.target_set_handler` (stub carries malformed `Callable` annotations)."""
    gizmo.target_set_handler(target, get=getter, set=setter, range=ranger)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Gizmo", "GizmoGroup", "Shape", "TargetHandler"]
