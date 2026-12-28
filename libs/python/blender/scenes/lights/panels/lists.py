"""Emitter selection, solo visibility, bulk adjustment, and the native lights list."""

from contextlib import ExitStack, nullcontext
from functools import partial
from itertools import chain
from typing import Annotated, Final

from bl_ui.space_view3d import VIEW3D_MT_select_object
import bpy
from expression import Ok, Option, option, try_downcast
import msgspec
import numpy

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.layout.properties import DataPath, Property
from rasm.addons.lifecycle.callbacks import Handler
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.lists import UIList
from rasm.addons.menus import Append
from rasm.addons.operators.dialogs import ScopeForm
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Cancelled, Finished, OperatorResult
from rasm.addons.panels import Panel
from rasm.addons.registration.declarations import Declarations
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.evaluation.updates import when_updated
from rasm.datablocks.ids.scopes import active_object, Scenes
from rasm.datablocks.rna.structs import bpy_type, context_member
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import WriteReport
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.recovery import RevertibleEdit
from rasm.lights.emitters import emitters, emitting, objects_in, strengths, TEMPERATURE
from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.transactions import commit

# --- [VALUES] ---------------------------------------------------------------------------

EMITTERS: Final = Resource[dict[int, frozenset[int]]](made=lambda _addon: nullcontext({}), file_scoped=True)

# --- [TYPES] ----------------------------------------------------------------------------


class Bulk(ScopeForm):
    """Multiplier on power and emission of emitters in scope, with optional blackbody temperature and exposure offset."""

    scope: Annotated[str, ScopeForm.choice(Scenes)]
    factor: Annotated[float, bpy.props.FloatProperty(name="Factor", description="Power and emission strength multiplier", min=0.0, soft_min=0.1, soft_max=10.0, precision=3, default=1.0)]
    exposure_delta: Annotated[float, bpy.props.FloatProperty(name="Exposure Delta", description="Stops added to each light's exposure", soft_min=-8.0, soft_max=8.0, default=0.0)]
    use_temperature: Annotated[bool, bpy.props.BoolProperty(name="Write Temperature", description="Write a blackbody color to every light")]
    temperature: Annotated[float, TEMPERATURE]


class Emissives(ScopeForm):
    """Scope of emissive objects to select."""

    scope: Annotated[str, ScopeForm.choice(Scenes)]


class LightList(msgspec.Struct, frozen=True, kw_only=True):
    """Emitter list with solo, bulk, and select operators."""

    def declarations(self, addon: Addon) -> Outcome[Declarations]:
        """Returns the emissive select menu entry, the light list panel and what finds the emitters again after an edit."""

        def edited(_scene: bpy.types.Scene, _updates: tuple[bpy.types.DepsgraphUpdate, ...]) -> Outcome[None]:
            EMITTERS[addon].clear()
            return Ok(None)

        watched = (bpy.types.Scene, bpy.types.Collection, bpy.types.Object, bpy.types.Light, bpy.types.Material, bpy.types.NodeTree)
        updates = Handler(bpy.app.handlers.depsgraph_update_post, when_updated(watched, edited))
        return bpy_type(bpy.types.Menu, VIEW3D_MT_select_object.__name__).map(lambda menu: (EMITTERS, updates, Append(target=menu, items=(Button(emissives_select),)), self.panel))

    @property
    def panel(self) -> Panel:
        """Emitter list, controls of the active light, and operator buttons."""

        def light(kind: type[bpy.types.Light], addon: Addon, context: bpy.types.Context) -> Option[bpy.types.Light]:
            return active_item(addon, context).bind(lambda item: option.of_optional(try_downcast(kind, item.data)))

        return Panel(
            key="light_list",
            title="Lights",
            items=(
                UIList[bpy.types.Object](
                    key="emitters",
                    collection=DataPath(bpy.types.Scene, "objects"),
                    active=DataPath(bpy.types.LayerObjects, "active"),
                    cells=(
                        Property(DataPath(bpy.types.Object, "hide_viewport"), text="", icon_only=True),
                        Property(DataPath(bpy.types.Object, "hide_render"), text="", icon_only=True),
                        Property(DataPath(bpy.types.Object, "lightgroup"), text="", search=DataPath(bpy.types.ViewLayer, "lightgroups")),
                    ),
                    side=(Button(light_solo), Button(light_unsolo)),
                    sort_by="type",
                    where=lambda addon, context, _ui, items: context_member(context, bpy.types.Scene).map(partial(_shown, addon, items)),
                ),
                *(
                    Property(DataPath(kind, member, owner=partial(light, kind)))
                    for kind, members in (
                        (bpy.types.Light, ("exposure", "normalize", "use_temperature", "temperature")),
                        (bpy.types.PointLight, ("energy", "shadow_soft_size")),
                        (bpy.types.SpotLight, ("energy", "shadow_soft_size", "spot_size", "spot_blend")),
                        (bpy.types.AreaLight, ("energy", "shape", "size", "size_y", "spread")),
                        (bpy.types.SunLight, ("energy", "angle")),
                    )
                    for member in members
                ),
                Button(light_bulk),
                Button(emissives_select),
            ),
            default_closed=True,
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def _shown(addon: Addon, items: "bpy.types.bpy_prop_collection[bpy.types.Object]", scene: bpy.types.Scene, /) -> list[bool]:
    """Returns which objects of the scene emit, found once until an edit, as a scene can hold thousands and the list asks at each redraw."""
    found, scene_uid = EMITTERS[addon], scene.session_uid
    if scene_uid not in found:
        found[scene_uid] = frozenset(item.session_uid for item in emitters(scene))
    uids = numpy.empty(len(items), numpy.int32)
    items.foreach_get("session_uid", uids)
    shown: list[bool] = numpy.isin(uids, tuple(found[scene_uid])).tolist()
    return shown


def active_item(_addon: Addon, context: bpy.types.Context) -> Option[bpy.types.Object]:
    """Returns the active object, the light a panel shows."""
    return context_member(context, bpy.types.ViewLayer).to_option().bind(lambda layer: option.of_optional(layer.objects.active))


def select_only(chosen_items: frozenset[bpy.types.Object], view_layer: bpy.types.ViewLayer) -> Outcome[None]:
    """Selects chosen objects of view layer alone."""
    return accumulated(
        bpy_call(item, item.select_set, selected, view_layer=view_layer) for item in view_layer.objects if (selected := item in chosen_items) != item.select_get(view_layer=view_layer)
    ).map(lambda _: None)


def _soloed(scene: bpy.types.Scene, chosen: bpy.types.Object | None, addon: Addon, /) -> Outcome[OperatorResult]:
    solo = RevertibleEdit.of(addon.manifest.id, "solo")
    hidden = Snapshot.of(bpy.types.Object, {"hide_render": True, "hide_viewport": True})
    others = tuple((item, hidden) for item in emitters(scene) if item != chosen) if chosen is not None else ()

    def finished(released: WriteReport | None, hid: WriteReport) -> OperatorResult:
        shown = frozenset(released.written) if released is not None else frozenset[str]()
        return Finished() if shown != frozenset(hid.written) else Cancelled(reason="Emitter visibility already matches the solo selection")

    with ExitStack() as rollback:
        edit = solo.revert(scene, scope=rollback, report=addon.log.faults).bind(
            lambda released: solo.apply(scene, others, scope=rollback, report=addon.log.faults).map(lambda hid: finished(released, hid))
        )
        return commit(edit, rollback)


@Operator.of()
def light_solo(call: Call) -> Outcome[OperatorResult]:
    """Hides other scene emitters, preserving their authored visibility."""
    return combined(context_member(call.context, bpy.types.Scene), context_member(call.context, bpy.types.ViewLayer).bind(active_object)).bind(lambda scene, item: _soloed(scene, item, call.addon))


@Operator.of()
def light_unsolo(call: Call) -> Outcome[OperatorResult]:
    """Releases every held solo visibility change in the scene."""
    return context_member(call.context, bpy.types.Scene).bind(lambda scene: _soloed(scene, None, call.addon))


@Operator.of(Bulk)
def light_bulk(call: Call[Bulk]) -> Outcome[OperatorResult]:
    """Multiplies power and emission in scope, optionally shifting exposure and writing blackbody temperature."""
    factor = call.properties.factor
    exposure_delta = call.properties.exposure_delta
    colored = dict[str, Value]({"use_temperature": True, "temperature": call.properties.temperature} if call.properties.use_temperature else {})

    def adjusted(owners: tuple[bpy.types.Scene | bpy.types.ViewLayer | bpy.types.Object, ...], /) -> Outcome[OperatorResult]:
        items = objects_in(owners)
        lights = dict.fromkeys(item.data for item in items if isinstance(item.data, bpy.types.PointLight | bpy.types.SpotLight | bpy.types.AreaLight | bpy.types.SunLight))
        materials = dict.fromkeys(slot.material for item in items for slot in item.material_slots if slot.material is not None)
        sockets = dict.fromkeys(socket for material in materials for socket, linked in strengths(material) if not linked)
        power = (Snapshot.of(type(light), {"energy": light.energy * factor, "exposure": light.exposure + exposure_delta, **colored}).apply(light) for light in lights)
        emission = (Snapshot.of(type(socket), {"default_value": socket.default_value * factor}).apply(socket) for socket in sockets)
        return Finished.of(WriteReport.join(chain(power, emission)), unchanged="No light or unlinked emission strength in scope takes a new value")

    return ScopeForm.chosen(call.properties).bind(lambda scope: scope.owners(call.context)).bind(adjusted)


@Operator.of(Emissives)
def emissives_select(call: Call[Emissives]) -> Outcome[OperatorResult]:
    """Selects emissive objects in scope."""
    return (
        combined(context_member(call.context, bpy.types.ViewLayer), ScopeForm.chosen(call.properties))
        .bind(
            lambda view_layer, choice: choice.owners(call.context).bind(
                lambda reached_owners: select_only(frozenset(item for item in objects_in(reached_owners) if not isinstance(item.data, bpy.types.Light) and emitting(item)), view_layer)
            )
        )
        .map(lambda _: Finished())
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LightList", "light_bulk", "light_solo", "light_unsolo"]
