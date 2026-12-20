"""Light group membership by rule, member selection, and lobe split children."""

from collections import defaultdict
from contextlib import ExitStack
from enum import auto, StrEnum
from functools import partial
from itertools import chain
from typing import Annotated, ClassVar, Final

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
from mathutils import Matrix
import msgspec

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.results import Answer, Done, Unchanged
from rasm.addons.commands.scopes import chosen, scope_choice, SCOPE_COLLECTION
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.datablocks.ids.blocks import released, retained
from rasm.datablocks.ids.marks import Mark
from rasm.datablocks.ids.ownership import Ownership, Saved
from rasm.datablocks.ids.references import Handle
from rasm.datablocks.ids.scopes import Scenes
from rasm.datablocks.rna.conditions import Setting
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.enums import choices
from rasm.datablocks.rna.paths import RnaPath, root_in, rooted
from rasm.datablocks.rna.values import converted_value, Value
from rasm.datablocks.rna.writes import written
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.recovery import Recovery
from rasm.editors.layout.buttons import OperatorButton
from rasm.editors.layout.controls import Property
from rasm.editors.layout.members import Member
from rasm.editors.layout.sections import Section
from rasm.records.faults import accumulated, Fault, joined, Outcome, Reason
from rasm.records.fields import label, Name
from rasm.scene_editing.lights.emitters import emitting, objects_in
from rasm.scene_editing.lights.lists import picked
from rasm.scene_editing.objects.collections import relinked
from rasm.scene_editing.objects.creation import spawned
from rasm.scene_editing.objects.selection import active_object
from rasm.scene_editing.objects.state import ObjectState

# --- [TYPES] ----------------------------------------------------------------------------


class Lobe(StrEnum):
    """Ray kind a split child reaches, valued by the `Object` visibility member it holds."""

    VISIBLE_DIFFUSE = auto()
    VISIBLE_GLOSSY = auto()
    VISIBLE_TRANSMISSION = auto()
    VISIBLE_VOLUME_SCATTER = auto()

    @property
    def label(self) -> str:
        """Name of the visibility member, naming split children and their light groups."""
        return bpy.types.Object.bl_rna.properties[self.value].name

    @property
    def slot(self) -> int:
        """Position among lobes, telling apart the split children of one light."""
        return tuple(Lobe).index(self)


# --- [MODELS] ---------------------------------------------------------------------------


class Grouping(StrEnum):
    """Native assignment modes for world, lamp and mesh emitters."""

    KEPT = "Kept"
    PER_EMITTER = "PerEmitter"
    SHARED = "Shared"
    UNGROUPED = "Ungrouped"

    def name_for(self, holder: bpy.types.Object | bpy.types.World, shared: Name, /) -> Option[str]:
        """Returns the group this rule writes or Nothing to preserve membership."""
        match self:
            case Grouping.KEPT:
                return NOTHING
            case Grouping.PER_EMITTER:
                return Some(light_group(holder.name))
            case Grouping.SHARED:
                return Some(light_group(shared))
            case Grouping.UNGROUPED:
                return Some("")


class Split(bpy.types.PropertyGroup):
    """Ray kinds split light reaches through children."""

    lobes: Annotated[
        set[str],
        bpy.props.EnumProperty(
            name="Lobes",
            description="Ray kinds with one split child each",
            items=tuple((lobe.value, lobe.label, bpy.types.Object.bl_rna.properties[lobe.value].description) for lobe in Lobe),
            options={"ENUM_FLAG"},
            default={lobe.value for lobe in Lobe},
        ),
    ]


class LightGroupEdits(msgspec.Struct, frozen=True, kw_only=True):
    """Light group operators and section."""

    children: ClassVar[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="split_child", saved=Saved.USED)
    cycles: ClassVar[Option[Setting]] = Some(
        Setting(descriptor=Descriptor(root=bpy.types.Context, owner=("scene", "render"), prop=bpy.types.RenderSettings.bl_rna.properties["engine"]), accepted=("CYCLES",))
    )

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Returns lobe child ownerships and section."""
        return LightGroupEdits.children, self.section()

    @staticmethod
    def section() -> Section:
        """Returns active object light group field and operators."""
        active = Some(lambda context: root_in(bpy.types.ViewLayer, context).bind(lambda layer: option.of_optional(layer.objects.active)))
        return Section(
            key="light_groups",
            rows=(
                Property(target=Member(root=bpy.types.Object, path=("lightgroup",), reach=active), search=Some(Member(root=bpy.types.ViewLayer, path=("lightgroups",)))),
                *(OperatorButton(target=command) for command in (light_groups_assign, light_group_select, light_split, light_split_toggle, light_unsplit)),
            ),
        )


# --- [TABLES] ---------------------------------------------------------------------------

GROUPINGS: Final = choices((kind.value, label(kind.name.lower()), "") for kind in Grouping)

# --- [PROPERTIES] -----------------------------------------------------------------------


class Assignment(bpy.types.PropertyGroup):
    """Light group rule per emitter kind and world with the owners it writes to."""

    lights: Annotated[str, bpy.props.EnumProperty(name="Lights", description="Group of each light object", items=GROUPINGS, default=Grouping.PER_EMITTER.value)]
    emissive: Annotated[str, bpy.props.EnumProperty(name="Emissive", description="Group of each emissive object", items=GROUPINGS, default=Grouping.SHARED.value)]
    world: Annotated[str, bpy.props.EnumProperty(name="World", description="World light group", items=GROUPINGS, default=Grouping.PER_EMITTER.value)]
    shared: Annotated[str, bpy.props.StringProperty(name="Shared Group", description="Group every holder of a shared rule joins", default="Emission")]
    scope: Annotated[str, scope_choice(Scenes)]
    collection: Annotated[str, SCOPE_COLLECTION]


# --- [OPERATIONS] -----------------------------------------------------------------------


def light_group(name: str, /) -> str:
    """Returns name as `ViewLayer.lightgroups` holds it, which replaces dots with underscores."""
    return name.replace(".", "_")


def selected_lights(view_layer: bpy.types.ViewLayer) -> dict[bpy.types.Object, bpy.types.Light]:
    """Returns selected objects with light data."""
    return {item: light for item in view_layer.objects.selected if isinstance(light := item.data, bpy.types.Light)}


def selected_splits(view_layer: bpy.types.ViewLayer, identity: Identity) -> dict[bpy.types.Object, tuple[bpy.types.Object, ...]]:
    """Returns selected split lights in selection order with children."""
    selected = selected_lights(view_layer)
    children = _split_children(selected, identity)
    return {master: tuple(item for item, _ in children[master]) for master in selected if master in children}


def _split_children(selected: dict[bpy.types.Object, bpy.types.Light], identity: Identity, /) -> dict[bpy.types.Object, list[tuple[bpy.types.Object, Mark]]]:
    """Indexes selected masters' marked children in data-block order."""
    children: defaultdict[bpy.types.Object, list[tuple[bpy.types.Object, Mark]]] = defaultdict(list)
    held = LightGroupEdits.children.held(identity.manifest.id) if selected else ()
    seq.iter(lambda row: children[row[0]].append(row[1]))((master, (item, mark)) for item, mark in held if isinstance(master := mark.of.to_optional(), bpy.types.Object) and master in selected)
    return children


# --- [COMPOSITION] ----------------------------------------------------------------------


@Operator.of(Assignment, condition=LightGroupEdits.cycles)
def light_groups_assign(call: Call[Assignment]) -> Outcome[Answer]:
    """Writes rule light groups to the emitters and worlds in scope."""
    properties = call.properties

    def applied(lights: Grouping, emissive: Grouping, world: Grouping, scope: tuple[bpy.types.Scene | bpy.types.ViewLayer | bpy.types.Object, ...]) -> Outcome[Answer]:
        worlds = dict.fromkeys(scene.world for owner in scope if isinstance(scene := owner.id_data, bpy.types.Scene) and scene.world is not None)
        rules = chain(((lights if isinstance(item.data, bpy.types.Light) else emissive, item) for item in objects_in(scope) if emitting(item)), ((world, item) for item in worlds))
        shared = converted_value(properties.shared, Name, "Shared Group") if Grouping.SHARED in {lights, emissive, world} else Ok(properties.shared)

        def assign(name: Name) -> Outcome[Answer]:
            return accumulated(written(holder, ("lightgroup",), group).map(lambda prior: prior.map(lambda _: group)) for rule, holder in rules for group in rule.name_for(holder, name).to_list()).map(
                lambda changes: (
                    Done(notes=(("INFO", f"Light groups {', '.join(sorted(names - {''}))}"),))
                    if (names := {group for change in changes for group in change.to_list()})
                    else Unchanged(reason="Every emitter and world in scope holds its light group")
                )
            )

        return shared.bind(assign)

    return joined(
        applied,
        converted_value(properties.lights, Grouping, "Light group assignment"),
        converted_value(properties.emissive, Grouping, "Light group assignment"),
        converted_value(properties.world, Grouping, "Light group assignment"),
        chosen(properties).bind(lambda scope: scope.owners(call.context)),
    )


@Operator.of(Empty, condition=LightGroupEdits.cycles)
def light_group_select(call: Call[Empty]) -> Outcome[Answer]:
    """Selects the objects in the active emitter's light group."""

    def selected(layer: bpy.types.ViewLayer, item: bpy.types.Object) -> Outcome[None]:
        groups = {item.lightgroup} - {""}
        return picked(frozenset(other for other in layer.objects if other.lightgroup in groups), layer)

    return rooted(bpy.types.ViewLayer, call.context).bind(lambda layer: active_object(layer).bind(partial(selected, layer))).map(lambda _: Done())


@Operator.of(Split, condition=LightGroupEdits.cycles)
def light_split(call: Call[Split]) -> Outcome[Answer]:
    """Splits selected lights into one light group child per ray kind."""
    lobes = call.properties.lobes
    chosen_lobes = tuple(lobe for lobe in Lobe if lobe.value in lobes)
    if not chosen_lobes:
        return Ok(Unchanged(reason="No lobe selected"))
    kept = frozenset(lobe.slot for lobe in chosen_lobes)
    identity, owner = call.identity, LightGroupEdits.children
    visibility = Recovery.before_after(identity.manifest.id, owner.key)
    hidden = Snapshot.of(bpy.types.Object, {("hide_render",): True})

    def split(view_layer: bpy.types.ViewLayer, master: bpy.types.Object, light: bpy.types.Light, stale: tuple[bpy.types.Object, ...]) -> Outcome[int]:
        group, holders = light_group(master.lightgroup or master.name), tuple(master.users_collection)

        def child(home: bpy.types.Collection, links: Snapshot, lobe: Lobe) -> Outcome[bpy.types.Object]:
            values: dict[RnaPath, Value] = {
                **{(other.value,): other is lobe for other in Lobe},
                ("visible_camera",): master.visible_camera and lobe is Lobe.VISIBLE_DIFFUSE,
                ("visible_shadow",): master.visible_shadow,
                ("hide_render",): False,
                ("lightgroup",): f"{group}_{lobe.label.lower()}",
            }
            state = ObjectState(parent=Some(Handle.of(master)), values=Some(Snapshot.of(bpy.types.Object, values)), placement=Some(Matrix.Identity(4)), hidden=Some(True))
            return (
                owner
                .made(identity.manifest.id, lambda: spawned(f"{master.name} {lobe.label}", light, home), of=Some(master), slot=Some(lobe.slot), scope=Some(rollback))
                .bind(lambda item: accumulated(relinked(collection, (item,), linked=True, scope=Some(rollback)) for collection in holders).map(lambda _: item))
                .bind(lambda item: accumulated((state.apply(item, (view_layer,)).map(lambda _: None), links.apply(item.light_linking).outcome)).map(lambda _: item))
            )

        with ExitStack() as rollback:
            return retained(
                joined(
                    lambda home, links: accumulated(child(home, links, lobe) for lobe in chosen_lobes),
                    option.of_optional(next(iter(holders), None)).to_result_with(lambda: Fault.of(Reason.ABSENT, master, member="users_collection")),
                    Snapshot.capture(master.light_linking),
                )
                .bind(lambda _: visibility.recorded(master, ((master, hidden),), lambda ends: ends))
                .bind(lambda _: released(stale)),
                rollback,
            )

    def selected(layer: bpy.types.ViewLayer) -> Outcome[Answer]:
        masters = selected_lights(layer)
        if not masters:
            return Ok(Unchanged(reason="No light selected"))
        children = _split_children(masters, identity)
        return accumulated(split(layer, master, light, tuple(item for item, mark in children.get(master, ()) if mark.slot.to_optional() not in kept)) for master, light in masters.items()).map(
            lambda _: Done()
        )

    return rooted(bpy.types.ViewLayer, call.context).bind(selected)


@Operator.of(Empty, condition=LightGroupEdits.cycles)
def light_split_toggle(call: Call[Empty]) -> Outcome[Answer]:
    """Swaps visibility of selected split lights and their children."""
    return rooted(bpy.types.ViewLayer, call.context).bind(
        lambda layer: (
            accumulated(ObjectState(hidden=Some(not item.hide_get(view_layer=layer))).apply(item, (layer,)) for master, children in held.items() for item in (master, *children)).map(lambda _: Done())
            if (held := selected_splits(layer, call.identity))
            else Ok(Unchanged(reason="No split light selected"))
        )
    )


@Operator.of(Empty, condition=LightGroupEdits.cycles)
def light_unsplit(call: Call[Empty]) -> Outcome[Answer]:
    """Removes split children and renders selected lights again."""

    def removed(view_layer: bpy.types.ViewLayer) -> Outcome[Answer]:
        match selected_splits(view_layer, call.identity):
            case held if held:
                recovery = Recovery.before_after(call.identity.manifest.id, LightGroupEdits.children.key)
                return accumulated(map(recovery.reverted, held)).bind(
                    lambda _: released(tuple(chain.from_iterable(held.values()))).map(lambda count: Done(notes=(("INFO", f"Removed {count} children"),)))
                )
            case _:
                return Ok(Unchanged(reason="No split light selected"))

    return rooted(bpy.types.ViewLayer, call.context).bind(removed)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Assignment", "Grouping", "LightGroupEdits", "Lobe", "Split", "light_group", "light_group_select", "light_groups_assign", "light_split", "light_split_toggle", "light_unsplit"]
