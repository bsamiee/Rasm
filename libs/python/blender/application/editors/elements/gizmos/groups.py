"""Declare and register native gizmo instances and editor groups."""

from collections.abc import Callable, Generator, Iterable, Mapping
from contextlib import contextmanager
from dataclasses import dataclass
from functools import partial
from itertools import starmap
from types import MappingProxyType
from typing import final, Literal, override, TYPE_CHECKING, TypeIs

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
import mathutils
import msgspec

from rasm.addons.commands.placements import filled, Pairs, Placement
from rasm.addons.input.keymaps import Location, nesting
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.acquisitions import Classes, Tier
from rasm.addons.registration.declarations import acquired_rows, Acquisitions, Declaration
from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.rna.conditions import Condition, satisfied
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import rna
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.rna.values import assign
from rasm.editors.elements.gizmos.shapes import Shape
from rasm.editors.elements.gizmos.targets import computed, gizmo_call, Target, TargetHandler, TargetUpdate
from rasm.editors.icons import Icon, icon_declarations, icon_value, IconValue
from rasm.editors.layout.members import At, Member, resolved_at, ResolvedMember
from rasm.editors.theme import display_color, Metrics, Shade, Theme
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.names import label

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

_STOCK_TARGETS = MappingProxyType({
    "GIZMO_GT_arrow_3d": ("offset", 0.0),
    "GIZMO_GT_dial_3d": ("offset", 0.0),
    "GIZMO_GT_move_3d": ("offset", (0.0,) * 3),
    **dict.fromkeys(("GIZMO_GT_cage_2d", "GIZMO_GT_cage_3d"), ("matrix", tuple(component for row in mathutils.Matrix.Identity(4) for component in row))),
})

# --- [TYPES] ----------------------------------------------------------------------------

type OperatorSlots = tuple[bpy.types.OperatorProperties, ...]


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
    """Gizmo group of parts in one editor region, holding each active target through its gesture."""

    key: Identifier
    space: "rna_enums.SpaceTypeItems"
    gizmos: tuple[Gizmo[S], ...]
    read: Callable[[bpy.types.Context], Outcome[Option[S]]]
    region: "rna_enums.RegionTypeItems" = "WINDOW"
    condition: Option[Condition] = NOTHING
    keymap: Option[str] = NOTHING
    options: frozenset[Literal["3D", "SCALE", "DEPTH_3D", "SELECT", "PERSISTENT", "SHOW_MODAL_ALL", "EXCLUDE_MODAL", "TOOL_INIT", "TOOL_FALLBACK_KEYMAP", "VR_REDRAWS"]] = frozenset({"PERSISTENT"})

    @property
    def prerequisites(self) -> tuple[Declaration, ...]:
        """Icon sets, member attachments, and commands the parts hold."""
        return tuple(held for part in self.gizmos for held in (*icon_declarations(part.icon), *acquired_rows(_declarations(part.bind))))

    def acquisitions(self, identity: Identity) -> Outcome[Acquisitions]:
        """Returns each custom shape, then the group class built when the interface tier opens and its icons resolve."""
        located = self.keymap.map(lambda name: nesting(name).map(lambda found: Some(found[0]))).default_value(Ok(NOTHING))
        shapes = tuple(part.kind for part in self.gizmos if isinstance(part.kind, Shape))
        return located.map(lambda keymap: (*shapes, (Tier.INTERFACE, Classes(build=partial(_grouped, self, identity, keymap)))))

    @contextmanager
    def ensured(self, identity: Identity) -> Generator[Outcome[None]]:
        """Links a group without `PERSISTENT` into every region of its type for the scope."""
        name = identity.name(bpy.types.GizmoGroup, self.key)
        added = bpy_call(name, bpy.types.WindowManager.gizmo_group_type_ensure, name)
        try:
            yield added
        finally:
            if added.is_ok():
                bpy.types.WindowManager.gizmo_group_type_unlink_delayed(name)


@final
@dataclass(frozen=True, slots=True)
class RnaTarget:
    """Bind a gizmo control to a native RNA member."""

    key: str
    member: Member[type[BpyStruct]] | ResolvedMember


@dataclass(slots=True, kw_only=True)
class _Placed[S]:
    gizmo: bpy.types.Gizmo
    model: Gizmo[S]
    targets: tuple[RnaTarget, ...]
    computed: tuple[TargetUpdate[S], ...]
    operators: OperatorSlots
    icon: Option[IconValue]
    attached: bool = True

    def attach(self, identity: Identity, context: bpy.types.Context) -> None:
        if self.targets and not self.gizmo.is_modal:
            self.attached = identity.telemetry.settled(_attach(self.gizmo, self.targets, context)).default_value(value=False)

    def position(self, identity: Identity, state: Option[S]) -> None:
        gizmo = self.gizmo
        if gizmo.is_modal and (self.targets or self.computed):
            return
        matrix = state.bind(lambda snapshot: identity.telemetry.settled(self.model.place(snapshot)).default_value(NOTHING)) if self.attached else NOTHING
        held = state if matrix.is_some() else NOTHING
        bound = not self.computed or identity.telemetry.settled(accumulated(sync(held) for sync in self.computed)).is_some()
        gizmo.hide = matrix.is_none() or not bound
        if isinstance(matrix, Some):
            gizmo.matrix_basis = matrix.value

    def draw(self, identity: Identity, theme: Theme, ui: bpy.types.ThemeUserInterface, state: Option[S]) -> None:
        self.position(identity, state)
        gizmo = self.gizmo
        if not gizmo.hide:
            color, highlight = map(display_color, self.model.role(ui))
            gizmo.color, gizmo.alpha = color[:3], color[3]
            gizmo.color_highlight, gizmo.alpha_highlight = highlight[:3], highlight[3]
            if isinstance(self.icon, Some):
                text = theme.text_hi if gizmo.is_highlight else theme.text
                identity.telemetry.faulted(_property(gizmo, "icon_value", self.icon.value(text)))

    def invoking(self, identity: Identity, context: bpy.types.Context, state: Option[S]) -> None:
        self.attach(identity, context)
        self.position(identity, state)
        seq.iter(identity.telemetry.faulted)(state.map2(lambda snapshot, prepare: prepare(context, self.gizmo, snapshot, self.operators), self.model.prepare).to_list())


# --- [OPERATIONS] -----------------------------------------------------------------------


def _grouped[S](group: GizmoGroup[S], identity: Identity, keymap: Option[Location]) -> Outcome[tuple[type[bpy.types.GizmoGroup]]]:
    reports, name = identity.telemetry, identity.name(bpy.types.GizmoGroup, group.key)

    def read(context: bpy.types.Context) -> Option[S]:
        return reports.settled(group.read(context)).default_value(NOTHING)

    def classed(parts: tuple[Callable[[bpy.types.GizmoGroup], Option[_Placed[S]]], ...]) -> tuple[type[bpy.types.GizmoGroup]]:
        class NativeGroup(bpy.types.GizmoGroup):
            bl_idname = name
            bl_label = label(group.key)
            bl_space_type = group.space
            bl_region_type = group.region

            _parts: dict[int, _Placed[S]]

            @override
            @classmethod
            def poll(cls, context: bpy.types.Context) -> bool:
                return satisfied(group.condition, context)

            @override
            def setup(self, context: bpy.types.Context) -> None:
                self._parts = {placed.gizmo.as_pointer(): placed for part in parts for placed in part(self).to_list()}

            @override
            def refresh(self, context: bpy.types.Context) -> None:
                seq.iter(lambda part: part.attach(identity, context))(self._parts.values())

            @override
            def draw_prepare(self, context: bpy.types.Context) -> None:
                metrics = Metrics.read(context)
                theme = Theme(space=group.space, region=group.region, preferences=metrics.preferences)
                state = read(context)
                seq.iter(lambda part: part.draw(identity, theme, metrics.theme.user_interface, state))(self._parts.values())

            @override
            def invoke_prepare(self, context: bpy.types.Context, gizmo: bpy.types.Gizmo) -> None:
                if (part := self._parts.get(gizmo.as_pointer())) is not None:
                    part.invoking(identity, context, read(context))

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


def _setup[S](model: Gizmo[S], identity: Identity) -> Outcome[Callable[[bpy.types.GizmoGroup], Option[_Placed[S]]]]:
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
    if _is_operated(binding):
        placements = tuple(placement.resolved(identity) for placement in binding)
    elif isinstance(binding, Member | TargetHandler):
        match tuple(defaults):
            case (key,):
                named = ((key, binding),)
            case _:
                return Error(Fault.of(Reason.ABSENT, model.kind, member="single target"))
    else:
        named = binding.items()

    def prepared(key: str, target: Target[S]) -> Outcome[RnaTarget | Callable[[bpy.types.Gizmo], TargetUpdate[S]]]:
        match target:
            case Member():
                return target.located(identity).bind(Member.bound).map(partial(RnaTarget, key))
            case TargetHandler():
                return (
                    target.fallback
                    .or_else(option.of_optional(defaults.get(key)))
                    .to_result_with(partial(Fault.of, Reason.ABSENT, model.kind, member=key))
                    .map(lambda fallback: partial(computed, target, key, identity, fallback))
                )

    def added(targets: tuple[RnaTarget | Callable[[bpy.types.Gizmo], TargetUpdate[S]], ...], icon: Option[IconValue], owner: bpy.types.GizmoGroup) -> Option[_Placed[S]]:
        reports = identity.telemetry
        created = reports.settled(gizmo_call(owner, kind, partial(owner.gizmos.new, kind)))
        if not isinstance(created, Some):
            return NOTHING
        gizmo = created.value
        properties = {"use_undo": bool(targets) or dragging, **model.properties}
        ready = reports.settled(
            combined(_operators(gizmo, placements), accumulated(_property(gizmo, name, value) for name, value in properties.items())).map(
                lambda operators, _: _Placed(
                    gizmo=gizmo,
                    model=model,
                    targets=tuple(member for member in targets if isinstance(member, RnaTarget)),
                    computed=tuple(bind(gizmo) for bind in targets if not isinstance(bind, RnaTarget)),
                    operators=operators,
                    icon=icon,
                )
            )
        )
        if ready.is_none():
            owner.gizmos.remove(gizmo)
        return ready

    return combined(accumulated(starmap(prepared, named)), icon_value(identity, model.icon)).map(lambda targets, icon: partial(added, targets, icon))


def _is_operated[S](binding: Target[S] | Mapping[str, Target[S]] | tuple[Placement, ...], /) -> TypeIs[tuple[Placement, ...]]:
    return isinstance(binding, tuple)


def _declarations[S](binding: Target[S] | Mapping[str, Target[S]] | tuple[Placement, ...]) -> Iterable[object]:
    if _is_operated(binding):
        return binding
    return (binding,) if isinstance(binding, Member | TargetHandler) else binding.values()


def _property(gizmo: bpy.types.Gizmo, member: str, value: object) -> Outcome[None]:
    return assign(gizmo, member, set(value) if isinstance(value, frozenset) else value).map_error(lambda error: Fault.of(BlenderReason.REFUSED, gizmo, error, member=member))


def _attach(gizmo: bpy.types.Gizmo, targets: tuple[RnaTarget, ...], context: bpy.types.Context) -> Outcome[bool]:
    def attach(key: str, setting: Descriptor, at: At) -> Outcome[bool]:
        return gizmo_call(gizmo, rna(setting.path), lambda: gizmo.target_set_prop(key, *at, index=setting.array_index.default_value(-1))).map(lambda _: True)

    return accumulated(resolved_at(target.member, context, context).bind(lambda held: held.starmap(partial(attach, target.key)).default_with(lambda: Ok(False))) for target in targets).map(all)


def _operators(gizmo: bpy.types.Gizmo, placements: tuple[tuple[str, Pairs], ...]) -> Outcome[OperatorSlots]:
    return accumulated(
        gizmo_call(gizmo, placed[0], partial(gizmo.target_set_operator, placed[0], index=index)).bind(lambda props: filled(placed, props).map(lambda _: props))
        for index, placed in enumerate(placements)
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Gizmo", "GizmoGroup", "OperatorSlots"]
