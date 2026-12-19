"""Light group membership by rule, member selection, and lobe split children."""

from contextlib import ExitStack
from enum import auto, StrEnum
from itertools import chain
from typing import Annotated, ClassVar, Final

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import Block
from mathutils import Matrix
import msgspec

from rasm.records.faults import accumulated, Fault, joined, Outcome, Reason
from rasm.records.fields import label, Name

from ...commands.operators import Answer, Call, Done, Empty, Operator, Unchanged
from ...data.ids.ownership import Ownership, released, retained, Saved
from ...data.ids.references import Handle
from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import Acquisitions
from ...data.rna.conditions import chosen, Scenes, scope_choice, SCOPE_COLLECTION, Setting
from ...data.rna.descriptors import converted_value, Descriptor, Value, written
from ...data.rna.enums import choices
from ...data.rna.paths import RnaPath, root_in, rooted
from ...data.rna.snapshots import Snapshot
from ...settings.recovery import Recovery
from ...ui.layout.members import Member
from ...ui.layout.rows import OperatorButton, Property
from ...ui.layout.sections import Section
from ..collections import relinked
from ..objects import active_object, ObjectState, spawned
from .emitters import emitters
from .lists import picked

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
    return {master: held for master in selected_lights(view_layer) if (held := LightGroupEdits.children.serving(identity, master))}


# --- [COMPOSITION] ----------------------------------------------------------------------


@Operator.of(Assignment, condition=LightGroupEdits.cycles)
def light_groups_assign(call: Call[Assignment]) -> Outcome[Answer]:
    """Writes rule light groups to the emitters and worlds in scope."""
    properties = call.properties
    choices = (properties.lights, properties.emissive, properties.world)

    def applied(rules: tuple[Grouping, ...], scope: tuple[bpy.types.Scene | bpy.types.ViewLayer | bpy.types.Object, ...]) -> Outcome[tuple[Option[str], ...]]:
        def wrote(grouping: Grouping, holder: bpy.types.Object | bpy.types.World, shared: Name) -> Outcome[Option[str]]:
            return grouping.name_for(holder, shared).map(lambda name: written(holder, ("lightgroup",), name).map(lambda prior: prior.map(lambda _: name))).default_value(Ok(NOTHING))

        shared = converted_value(properties.shared, Name, "Shared Group") if Grouping.SHARED in rules else Ok(properties.shared)
        objects = dict.fromkeys(item for owner in scope for item in emitters(owner))
        worlds = dict.fromkeys(world for owner in scope for scene in (owner.id_data,) if isinstance(scene, bpy.types.Scene) for world in option.of_optional(scene.world).to_list())
        return shared.bind(
            lambda name: accumulated((*(wrote(rules[0] if isinstance(item.data, bpy.types.Light) else rules[1], item, name) for item in objects), *(wrote(rules[2], world, name) for world in worlds)))
        )

    return joined(applied, accumulated(converted_value(choice, Grouping, "Light group assignment") for choice in choices), chosen(properties).bind(lambda scope: scope.owners(call.context))).map(
        lambda changes: (
            Some(tuple(name for change in changes for name in change.to_list()))
            .filter(bool)
            .map(lambda names: Done(notes=(("INFO", f"Light groups {', '.join(sorted(frozenset(names) - {''}))}"),)))
            .default_value(Unchanged(reason="Every emitter and world in scope holds its light group"))
        )
    )


@Operator.of(Empty, condition=LightGroupEdits.cycles)
def light_group_select(call: Call[Empty]) -> Outcome[Answer]:
    """Selects the objects in the active emitter's light group."""
    return (
        rooted(bpy.types.ViewLayer, call.context)
        .bind(lambda layer: active_object(layer).bind(lambda item: picked(frozenset(other for other in layer.objects if item.lightgroup if other.lightgroup == item.lightgroup), layer)))
        .map(lambda _: Done())
    )


@Operator.of(Split, condition=LightGroupEdits.cycles)
def light_split(call: Call[Split]) -> Outcome[Answer]:
    """Splits selected lights into one light group child per ray kind."""
    lobes = frozenset(map(Lobe, call.properties.lobes))
    identity = call.identity
    visibility = Recovery.before_after(identity, LightGroupEdits.children.key)

    def split(master: bpy.types.Object, light: bpy.types.Light, view_layer: bpy.types.ViewLayer) -> Outcome[tuple[bpy.types.Object, ...]]:
        group, holders = light_group(master.lightgroup or master.name), tuple(master.users_collection)
        kept = frozenset(lobe.slot for lobe in lobes)
        stale = tuple(item for item, mark in LightGroupEdits.children.held(identity) if mark.of == Some(master) and mark.slot.filter(kept.__contains__).is_none())

        def child(lobe: Lobe, links: Snapshot, home: bpy.types.Collection) -> Outcome[bpy.types.Object]:
            values: dict[RnaPath, Value] = {
                **{(other.value,): other is lobe for other in Lobe},
                ("visible_camera",): master.visible_camera and lobe is Lobe.VISIBLE_DIFFUSE,
                ("visible_shadow",): master.visible_shadow,
                ("hide_render",): False,
                ("lightgroup",): f"{group}_{lobe.label.lower()}",
            }
            state = ObjectState(parent=Some(Handle.of(master)), values=Some(Snapshot.of(bpy.types.Object, values)), placement=Some(Matrix.Identity(4)), hidden=Some(True))
            return (
                LightGroupEdits.children
                .made(identity, lambda: spawned(f"{master.name} {lobe.label}", light, home), of=Some(master), slot=Some(lobe.slot), scope=Some(rollback))
                .bind(lambda item: accumulated(relinked(collection, (item,), linked=True) for collection in holders).map(lambda _: item))
                .bind(lambda item: accumulated((state.apply(item, (view_layer,)).map(lambda _: None), links.apply(item.light_linking).outcome)).map(lambda _: item))
            )

        hidden = Snapshot.of(bpy.types.Object, {("hide_render",): True})

        with ExitStack() as rollback:
            return retained(
                Block
                .of_seq(holders)
                .try_head()
                .to_result_with(lambda: Fault.of(Reason.ABSENT, master, member="users_collection"))
                .bind(lambda home: Snapshot.capture(master.light_linking).bind(lambda links: accumulated(child(lobe, links, home) for lobe in Lobe if lobe in lobes)))
                .bind(lambda children: visibility.recorded(master, ((master, hidden),), lambda ends: ends).bind(lambda _: released(stale)).map(lambda _: children)),
                rollback,
            )

    return (
        rooted(bpy.types.ViewLayer, call.context).bind(
            lambda layer: (
                accumulated(split(master, light, layer) for master, light in selected.items()).map(lambda _: Done())
                if (selected := selected_lights(layer))
                else Ok(Unchanged(reason="No light selected"))
            )
        )
        if lobes
        else Ok(Unchanged(reason="No lobe selected"))
    )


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
                recovery = Recovery.before_after(call.identity, LightGroupEdits.children.key)
                return accumulated(map(recovery.reverted, held)).bind(
                    lambda _: released(tuple(chain.from_iterable(held.values()))).map(lambda count: Done(notes=(("INFO", f"Removed {count} children"),)))
                )
            case _:
                return Ok(Unchanged(reason="No split light selected"))

    return rooted(bpy.types.ViewLayer, call.context).bind(removed)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Assignment", "Grouping", "LightGroupEdits", "Lobe", "Split", "light_group", "light_group_select", "light_groups_assign", "light_split", "light_split_toggle", "light_unsplit"]
