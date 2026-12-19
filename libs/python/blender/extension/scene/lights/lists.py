"""Emitter selection, solo visibility, bulk adjustment, and the native lights list."""

from functools import partial
from itertools import chain
from typing import Annotated, ClassVar

from bl_ui.space_view3d import VIEW3D_MT_select_object
import bpy
from expression import Ok, Option, option, Some, try_downcast
import msgspec

from rasm.records.faults import accumulated, joined, Outcome

from ...commands.operators import Answer, answered, Call, Done, Empty, Operator, Unchanged
from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import acquired_rows, Acquisitions
from ...data.rna.conditions import chosen, Scenes, scope_choice, SCOPE_COLLECTION
from ...data.rna.descriptors import Value
from ...data.rna.paths import RnaPath, root_in, rooted, subclass
from ...data.rna.snapshots import Applied, assigned, Snapshot
from ...settings.attachments import Attached, Attachment
from ...ui.elements.menus import Append
from ...ui.layout.lists import ItemList
from ...ui.layout.members import Member
from ...ui.layout.rows import OperatorButton, Property
from ...ui.layout.sections import Section
from ..objects import active_object, ObjectState, reconciled
from .emitters import emitters, emitting, strengths
from .photometry import TEMPERATURE

# --- [MODELS] ---------------------------------------------------------------------------


class Solo(bpy.types.PropertyGroup):
    """Emitter visibility before solo, held while solo hides the emitter."""

    hidden: Annotated[bool, bpy.props.BoolProperty(name="Hidden", description="Solo hides the emitter")]
    render: Annotated[bool, bpy.props.BoolProperty(name="Render", description="Shown in renders before solo", default=True)]
    viewport: Annotated[bool, bpy.props.BoolProperty(name="Viewport", description="Shown in viewports before solo", default=True)]


class Bulk(bpy.types.PropertyGroup):
    """Multiplier on power and emission of emitters in scope, with optional blackbody temperature and exposure offset."""

    scope: Annotated[str, scope_choice(Scenes)]
    collection: Annotated[str, SCOPE_COLLECTION]
    factor: Annotated[float, bpy.props.FloatProperty(name="Factor", description="Power and emission strength multiplier", min=0.0, soft_min=0.1, soft_max=10.0, precision=3, default=1.0)]
    exposure_delta: Annotated[float, bpy.props.FloatProperty(name="Exposure Delta", description="Stops added to each light's Blender 5.4 exposure", soft_min=-8.0, soft_max=8.0, default=0.0)]
    use_temperature: Annotated[bool, bpy.props.BoolProperty(name="Write Temperature", description="Write a blackbody color to every light")]
    temperature: Annotated[float, TEMPERATURE]


class Emissives(bpy.types.PropertyGroup):
    """Scope of emissive objects to select."""

    scope: Annotated[str, scope_choice(Scenes)]
    collection: Annotated[str, SCOPE_COLLECTION]


class LightList(msgspec.Struct, frozen=True, kw_only=True):
    """Emitter list with solo, bulk, and select operators."""

    solo: ClassVar[Attachment[Solo]] = Attachment(key="solo", form=Solo, owner=bpy.types.Object)

    def acquisitions(self, _identity: Identity) -> Outcome[Acquisitions]:
        """Returns solo attachment, emissive select menu entry, and section."""
        return subclass(bpy.types.Menu, VIEW3D_MT_select_object.__name__).map(
            lambda menu: (self.solo, Append(target=menu, rows=(OperatorButton(target=emissives_select),)), *acquired_rows((self.section(),)))
        )

    @staticmethod
    def section() -> Section:
        """Returns emitter list, active 5.4 light controls, and operator buttons."""

        def light(kind: type[bpy.types.Light], context: bpy.types.Context) -> Option[bpy.types.Light]:
            return root_in(bpy.types.ViewLayer, context).bind(lambda layer: option.of_optional(layer.objects.active)).bind(lambda item: option.of_optional(try_downcast(kind, item.data)))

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
                        (bpy.types.PointLight, ("energy", "shadow_soft_size")),
                        (bpy.types.SpotLight, ("energy", "shadow_soft_size")),
                        (bpy.types.AreaLight, ("energy", "size", "spread")),
                        (bpy.types.SunLight, ("energy", "angle")),
                    )
                    for member in members
                ),
                *(Property(target=Member(root=bpy.types.Light, path=(member,), reach=Some(partial(light, bpy.types.Light)))) for member in ("exposure", "normalize", "use_temperature", "temperature")),
                OperatorButton(target=light_bulk),
                OperatorButton(target=emissives_select),
            ),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def picked(chosen_items: frozenset[bpy.types.Object], view_layer: bpy.types.ViewLayer) -> Outcome[None]:
    """Selects chosen objects of view layer alone."""
    return accumulated(reconciled(ObjectState(selected=Some(item in chosen_items)), item, (view_layer,)) for item in view_layer.objects).map(lambda _: None)


def shown_state(*, render: bool, viewport: bool) -> Snapshot:
    """Returns `Object` snapshot writing render and viewport visibility."""
    return Snapshot.of(bpy.types.Object, {("hide_render",): not render, ("hide_viewport",): not viewport})


def restored_visibility(item: bpy.types.Object, solo: Attached[Solo]) -> Outcome[None]:
    """Restores emitter visibility solo held, clearing its solo mark."""
    held = solo.struct(item)
    return shown_state(render=held.render, viewport=held.viewport).apply(item).outcome.bind(lambda _: assigned(held, {("hidden",): False}))


@Operator.of(Empty)
def light_solo(call: Call[Empty]) -> Outcome[Answer]:
    """Hides every other scene emitter, storing visibility for unsolo."""

    def updated(chosen_item: bpy.types.Object, scene: bpy.types.Scene, solo: Attached[Solo], /) -> Outcome[Answer]:
        emit = frozenset(emitters(scene))
        rows = tuple((item, solo.struct(item).hidden) for item in scene.objects if item in emit or solo.stored(item))
        hidden = shown_state(render=False, viewport=False)

        def hide(item: bpy.types.Object, /) -> Outcome[None]:
            return assigned(solo.struct(item), {("hidden",): True, ("render",): not item.hide_render, ("viewport",): not item.hide_viewport}).bind(lambda _: hidden.apply(item).outcome)

        changes = (
            *(restored_visibility(item, solo) for item, held in rows if held and (item == chosen_item or item not in emit)),
            *(hide(item) for item, held in rows if not held and item != chosen_item and item in emit),
        )
        return accumulated(changes).map(lambda _: Done()) if changes else Ok(Unchanged(reason="Solo hides every other emitter"))

    return joined(updated, rooted(bpy.types.ViewLayer, call.context).bind(active_object), rooted(bpy.types.Scene, call.context), LightList.solo.bound(call.identity))


@Operator.of(Empty)
def light_unsolo(call: Call[Empty]) -> Outcome[Answer]:
    """Restores the emitters solo hid."""
    return joined(
        lambda scene, solo: (
            accumulated(restored_visibility(item, solo) for item in hidden).map(lambda _: Done())
            if (hidden := tuple(item for item in scene.objects if solo.stored(item) if solo.struct(item).hidden))
            else Ok(Unchanged(reason="Solo hides no emitter"))
        ),
        rooted(bpy.types.Scene, call.context),
        LightList.solo.bound(call.identity),
    )


@Operator.of(Bulk)
def light_bulk(call: Call[Bulk]) -> Outcome[Answer]:
    """Multiplies power and emission in scope, optionally shifting exposure and writing blackbody temperature."""
    factor = call.properties.factor
    exposure_delta = call.properties.exposure_delta
    colored = dict[RnaPath, Value]({("use_temperature",): True, ("temperature",): call.properties.temperature} if call.properties.use_temperature else {})

    def adjusted(owners: tuple[bpy.types.Scene | bpy.types.ViewLayer | bpy.types.Object, ...], /) -> Outcome[Answer]:
        items = tuple(dict.fromkeys(item for owner in owners for item in ((owner,) if isinstance(owner, bpy.types.Object) else owner.objects)))
        lights = dict.fromkeys(item.data for item in items if isinstance(item.data, bpy.types.PointLight | bpy.types.SpotLight | bpy.types.AreaLight | bpy.types.SunLight))
        materials = dict.fromkeys(slot.material for item in items for slot in item.material_slots if slot.material is not None)
        sockets = dict.fromkeys(socket for material in materials for socket, linked in strengths(material) if not linked)
        power = (
            Snapshot.of(type(light), {("energy",): light.energy * factor, **({("exposure",): light.exposure + exposure_delta} if exposure_delta else {}), **colored}).apply(light) for light in lights
        )
        emission = (Snapshot.of(type(socket), {("default_value",): socket.default_value * factor}).apply(socket) for socket in sockets)
        return answered(Applied.join(chain(power, emission)), "No light or unlinked emission strength in scope takes a new value")

    return chosen(call.properties).bind(lambda scope: scope.owners(call.context)).bind(adjusted)


@Operator.of(Emissives)
def emissives_select(call: Call[Emissives]) -> Outcome[Answer]:
    """Selects emissive objects in scope."""
    return joined(
        lambda view_layer, choice: choice.owners(call.context).bind(
            lambda reached_owners: picked(frozenset(item for owner in reached_owners for item in emitters(owner) if not isinstance(item.data, bpy.types.Light)), view_layer)
        ),
        rooted(bpy.types.ViewLayer, call.context),
        chosen(call.properties),
    ).map(lambda _: Done())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Bulk", "Emissives", "LightList", "Solo", "emissives_select", "light_bulk", "light_solo", "light_unsolo", "picked"]
