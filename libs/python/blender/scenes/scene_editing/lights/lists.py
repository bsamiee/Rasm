"""Emitter selection, solo visibility, bulk adjustment, and the native lights list."""

from contextlib import ExitStack
from functools import partial
from itertools import chain
from typing import Annotated

from bl_ui.space_view3d import VIEW3D_MT_select_object
import bpy
from expression import Ok, Option, option, Some, try_downcast
import msgspec

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.results import Answer, answered, Done, Unchanged
from rasm.addons.commands.scopes import chosen, scope_choice, SCOPE_COLLECTION
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import acquired_rows, Acquisitions
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.scopes import Scenes
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.structs import bpy_type, context_member
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import WriteReport
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.recovery import Recovery
from rasm.editors.elements.menus import Append
from rasm.editors.layout.buttons import OperatorButton
from rasm.editors.layout.controls import Property
from rasm.editors.layout.lists.items import ItemList
from rasm.editors.layout.members import Member
from rasm.editors.layout.sections import Section
from rasm.records.faults import accumulated, combined, completed, Outcome
from rasm.records.transactions import commit
from rasm.scene_editing.lights.emitters import emitters, emitting, objects_in, strengths
from rasm.scene_editing.lights.photometry import TEMPERATURE
from rasm.scene_editing.objects.selection import active_object

# --- [TYPES] ----------------------------------------------------------------------------


class Bulk(bpy.types.PropertyGroup):
    """Multiplier on power and emission of emitters in scope, with optional blackbody temperature and exposure offset."""

    scope: Annotated[str, scope_choice(Scenes)]
    collection: Annotated[str, SCOPE_COLLECTION]
    factor: Annotated[float, bpy.props.FloatProperty(name="Factor", description="Power and emission strength multiplier", min=0.0, soft_min=0.1, soft_max=10.0, precision=3, default=1.0)]
    exposure_delta: Annotated[float, bpy.props.FloatProperty(name="Exposure Delta", description="Stops added to each light's exposure", soft_min=-8.0, soft_max=8.0, default=0.0)]
    use_temperature: Annotated[bool, bpy.props.BoolProperty(name="Write Temperature", description="Write a blackbody color to every light")]
    temperature: Annotated[float, TEMPERATURE]


class Emissives(bpy.types.PropertyGroup):
    """Scope of emissive objects to select."""

    scope: Annotated[str, scope_choice(Scenes)]
    collection: Annotated[str, SCOPE_COLLECTION]


class LightList(msgspec.Struct, frozen=True, kw_only=True):
    """Emitter list with solo, bulk, and select operators."""

    def acquisitions(self, _identity: Identity) -> Outcome[Acquisitions]:
        """Returns the emissive select menu entry and the light list section."""
        return bpy_type(bpy.types.Menu, VIEW3D_MT_select_object.__name__).map(lambda menu: (Append(target=menu, rows=(OperatorButton(target=emissives_select),)), *acquired_rows((self.section(),))))

    @staticmethod
    def section() -> Section:
        """Returns emitter list, active 5.4 light controls, and operator buttons."""

        def light(kind: type[bpy.types.Light], context: bpy.types.Context) -> Option[bpy.types.Light]:
            return (
                context_member(context, bpy.types.ViewLayer)
                .to_option()
                .bind(lambda layer: option.of_optional(layer.objects.active))
                .bind(lambda item: option.of_optional(try_downcast(kind, item.data)))
            )

        return Section(
            key="light_list",
            title=Some("Lights"),
            rows=(
                ItemList[bpy.types.PropertyGroup, bpy.types.Object](
                    key="emitters",
                    collection=Member(root=bpy.types.Scene, path=("objects",)),
                    active=Some(Member(root=bpy.types.LayerObjects, path=("active",))),
                    cells=(
                        Property(target=Member(root=bpy.types.Object, path=("hide_viewport",)), keywords={"text": "", "icon_only": True}),
                        Property(target=Member(root=bpy.types.Object, path=("hide_render",)), keywords={"text": "", "icon_only": True}),
                        Property(target=Member(root=bpy.types.Object, path=("lightgroup",)), keywords={"text": ""}, search=Some(Member(root=bpy.types.ViewLayer, path=("lightgroups",)))),
                    ),
                    where=Some(lambda _context, _ui, item: Ok(emitting(item))),
                    order=Some("type"),
                    side=(OperatorButton(target=light_solo), OperatorButton(target=light_unsolo)),
                ),
                *(
                    Property(target=Member(root=kind, path=(member,), reach=Some(partial(light, kind))))
                    for kind, members in (
                        (bpy.types.Light, ("exposure", "normalize", "use_temperature", "temperature")),
                        (bpy.types.PointLight, ("energy", "shadow_soft_size")),
                        (bpy.types.SpotLight, ("energy", "shadow_soft_size", "spot_size", "spot_blend")),
                        (bpy.types.AreaLight, ("energy", "shape", "size", "size_y", "spread")),
                        (bpy.types.SunLight, ("energy", "angle")),
                    )
                    for member in members
                ),
                OperatorButton(target=light_bulk),
                OperatorButton(target=emissives_select),
            ),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def picked(chosen_items: frozenset[bpy.types.Object], view_layer: bpy.types.ViewLayer) -> Outcome[None]:
    """Selects chosen objects of view layer alone."""
    return accumulated(
        bpy_call(item, item.select_set, selected, view_layer=view_layer) for item in view_layer.objects if (selected := item in chosen_items) != item.select_get(view_layer=view_layer)
    ).map(lambda _: None)


def _soloed(scene: bpy.types.Scene, chosen: bpy.types.Object | None, identity: Identity, /) -> Outcome[Answer]:
    recovery = Recovery.before_after(identity.manifest.id, "solo")
    hidden = Snapshot.of(bpy.types.Object, {("hide_render",): True, ("hide_viewport",): True})
    wanted = frozenset(item for item in emitters(scene) if item != chosen) if chosen is not None else frozenset()
    held = frozenset(item for item in scene.objects if item.get(recovery.stored.name) is not None)
    changed = tuple(item for item in scene.objects if (item in held) != (item in wanted))
    with ExitStack() as rollback:
        changes = (
            (
                recovery.reverted(item, scope=rollback, report=identity.telemetry.faulted)
                if item in held
                else recovery.recorded(item, ((item, hidden),), lambda ends: ends, scope=rollback, report=identity.telemetry.faulted)
            ).map(lambda _: None)
            for item in changed
        )
        return commit(completed(changes).map(lambda _: Done()) if changed else Ok(Unchanged(reason="Emitter visibility already matches the solo selection")), rollback)


@Operator.of(Empty)
def light_solo(call: Call[Empty]) -> Outcome[Answer]:
    """Hides other scene emitters, preserving their authored visibility."""
    return combined(context_member(call.context, bpy.types.Scene), context_member(call.context, bpy.types.ViewLayer).bind(active_object)).bind(lambda scene, item: _soloed(scene, item, call.identity))


@Operator.of(Empty)
def light_unsolo(call: Call[Empty]) -> Outcome[Answer]:
    """Releases every held solo visibility change in the scene."""
    return context_member(call.context, bpy.types.Scene).bind(lambda scene: _soloed(scene, None, call.identity))


@Operator.of(Bulk)
def light_bulk(call: Call[Bulk]) -> Outcome[Answer]:
    """Multiplies power and emission in scope, optionally shifting exposure and writing blackbody temperature."""
    factor = call.properties.factor
    exposure_delta = call.properties.exposure_delta
    colored = dict[RnaPath, Value]({("use_temperature",): True, ("temperature",): call.properties.temperature} if call.properties.use_temperature else {})

    def adjusted(owners: tuple[bpy.types.Scene | bpy.types.ViewLayer | bpy.types.Object, ...], /) -> Outcome[Answer]:
        items = objects_in(owners)
        lights = dict.fromkeys(item.data for item in items if isinstance(item.data, bpy.types.PointLight | bpy.types.SpotLight | bpy.types.AreaLight | bpy.types.SunLight))
        materials = dict.fromkeys(slot.material for item in items for slot in item.material_slots if slot.material is not None)
        sockets = dict.fromkeys(socket for material in materials for socket, linked in strengths(material) if not linked)
        power = (Snapshot.of(type(light), {("energy",): light.energy * factor, ("exposure",): light.exposure + exposure_delta, **colored}).apply(light) for light in lights)
        emission = (Snapshot.of(type(socket), {("default_value",): socket.default_value * factor}).apply(socket) for socket in sockets)
        return answered(WriteReport.join(chain(power, emission)), "No light or unlinked emission strength in scope takes a new value")

    return chosen(call.properties).bind(lambda scope: scope.owners(call.context)).bind(adjusted)


@Operator.of(Emissives)
def emissives_select(call: Call[Emissives]) -> Outcome[Answer]:
    """Selects emissive objects in scope."""
    return (
        combined(context_member(call.context, bpy.types.ViewLayer), chosen(call.properties))
        .bind(
            lambda view_layer, choice: choice.owners(call.context).bind(
                lambda reached_owners: picked(frozenset(item for item in objects_in(reached_owners) if not isinstance(item.data, bpy.types.Light) and emitting(item)), view_layer)
            )
        )
        .map(lambda _: Done())
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Bulk", "LightList", "light_bulk", "light_solo", "light_unsolo"]
