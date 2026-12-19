"""Emitter discovery, active emitter list, solo, bulk power/temperature edits, emissive selection, and owned mesh lights."""

from collections.abc import Callable, Iterable, Mapping
from functools import partial
from types import MappingProxyType
from typing import Annotated, ClassVar, Final

from bl_ui.space_view3d import VIEW3D_MT_light_add, VIEW3D_MT_select_object
import bpy
from expression import Error, NOTHING, Ok, Option, option, Some, try_downcast
from expression.extra.result import catch
from mathutils import Color
import msgspec
import numpy

from rasm.records import accumulated, Fault, joined, Outcome, paired, reached, Retention, typed

from ...commands.operators import Answer, answered, Call, Done, Empty, Operator, Unchanged
from ...data.ids.ids import Handle, IdName
from ...data.ids.ownership import kept_block, Ownership, Saved
from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import acquired_rows, Acquisitions
from ...data.rna.conditions import chosen, Scenes, scope_choice, SCOPE_COLLECTION
from ...data.rna.descriptors import Descriptor, Value, written
from ...data.rna.paths import RnaPath, root_in, rooted
from ...data.rna.properties import reconciling, redeclared
from ...data.rna.snapshots import Applied, assigned, Snapshot
from ...errors import HostReason
from ...nodes.expressions import lowered
from ...nodes.graph import Expr, mixed
from ...nodes.interface import socket_at
from ...nodes.reconcile import active_output, emptied, feeds, nested, tree_of
from ...nodes.reconcile import reconciled as nodes_reconciled
from ...settings.attachments import Attached, Attachment
from ...ui.elements.menus import Append
from ...ui.layout.lists import ItemList
from ...ui.layout.members import Member
from ...ui.layout.rows import OperatorButton, Property
from ...ui.layout.sections import Section
from ...ui.layout.values import Store
from ..objects import active_object, ObjectState, reconciled, shaped, spawned, VERTEX

# --- [CONSTANTS] ------------------------------------------------------------------------

TEMPERATURE: Final = redeclared(Descriptor.of(bpy.types.Light, ("temperature",), bpy.types.FloatProperty).prop)
EXPOSURE: Final = redeclared(Descriptor.of(bpy.types.Light, ("exposure",), bpy.types.FloatProperty).prop)

# --- [MODELS] ---------------------------------------------------------------------------


class MeshLight(bpy.types.PropertyGroup):
    """Emissive square a person edits as one light."""

    size: Annotated[float, bpy.props.FloatProperty(name="Size", description="Square edge length", subtype="DISTANCE", min=0.0, soft_min=0.05, soft_max=5.0, default=1.0)]
    strength: Annotated[float, bpy.props.FloatProperty(name="Strength", description="Emission strength", min=0.0, soft_max=100.0, default=1.0)]
    color: Annotated[Color, bpy.props.FloatVectorProperty(name="Color", description="Emission filter", subtype="COLOR", size=3, default=(1.0, 1.0, 1.0))]
    use_temperature: Annotated[bool, bpy.props.BoolProperty(name="Blackbody", description="Filter a blackbody color", default=True)]
    temperature: Annotated[float, TEMPERATURE]
    single_sided: Annotated[bool, bpy.props.BoolProperty(name="Single Sided", description="Front face alone emits", default=True)]
    constant: Annotated[bool, bpy.props.BoolProperty(name="Constant Falloff", description="Strength equal at every distance")]
    camera: Annotated[bool, bpy.props.BoolProperty(name="Camera", description="Visible to camera")]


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


class MeshLights(msgspec.Struct, frozen=True, kw_only=True):
    """Mesh light attachment, add operator, and section."""

    retention: Option[Callable[[Identity], Outcome[Retention]]] = NOTHING

    @staticmethod
    def reshaped(light: Handle[bpy.types.Object], identity: Identity) -> Outcome[Option[str]]:
        """Reconciles mesh light to its stored group in deferred write.

        Args:
            light: Handle of mesh light object.
            identity: Identity binding attachment and marking owned data.

        Returns:
            `Nothing` naming no undo step, or `absent`, `unregistered`, `unreadable`, and `lit` faults.
        """
        return light.resolve().bind(lambda item: MeshLights.attachment.read(identity, item).bind(lambda group: lit(group, item, identity))).map(lambda _: NOTHING)

    attachment: ClassVar[Attachment[MeshLight]] = Attachment(key="mesh_light", form=MeshLight, owner=bpy.types.Object, changed=Some(partial(reconciling, bpy.types.Object, reshaped)))
    light: ClassVar[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="mesh_light", saved=Saved.USED, single=False)
    material: ClassVar[Ownership[bpy.types.Material]] = Ownership(kind=bpy.types.Material, key="mesh_light", saved=Saved.USED)

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Returns attachment, ownerships, add operator, its Add Light menu entry, and section."""
        return MeshLights.attachment, MeshLights.light, MeshLights.material, Append(target=VIEW3D_MT_light_add, rows=(OperatorButton(target=mesh_light_add),)), *acquired_rows((self.section(),))

    def section(self) -> Section[MeshLight]:
        """Returns mesh light section of active object."""
        return Section(key="mesh_light", store=Some(Store(attachment=MeshLights.attachment, host=Some(Member(root=bpy.types.LayerObjects, path=("active",))), retention=self.retention)))


class LightList(msgspec.Struct, frozen=True, kw_only=True):
    """Emitter list with solo, bulk, and select operators."""

    solo: ClassVar[Attachment[Solo]] = Attachment(key="solo", form=Solo, owner=bpy.types.Object)

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Returns solo attachment, emissive select menu entry, and section."""
        return LightList.solo, Append(target=VIEW3D_MT_select_object, rows=(OperatorButton(target=emissives_select),)), *acquired_rows((self.section(),))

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


def strengths(material: bpy.types.Material) -> tuple[tuple[bpy.types.NodeSocketFloat, bool], ...]:
    """Returns linked or positive Emission and Principled BSDF strength sockets reaching active Cycles output, each with whether a valid unmuted link feeds it."""
    emitted: Mapping[type[bpy.types.Node], str] = MappingProxyType({bpy.types.ShaderNodeEmission: "Strength", bpy.types.ShaderNodeBsdfPrincipled: "Emission Strength"})
    roots = option.of_optional(material.node_tree).to_list()
    fed = feeds(nested(roots))

    def expanded(
        state: tuple[bpy.types.Node, bpy.types.NodeSocket, tuple[bpy.types.ShaderNodeGroup, ...]],
    ) -> Iterable[tuple[bpy.types.Node, bpy.types.NodeSocket, tuple[bpy.types.ShaderNodeGroup, ...]]]:
        node, socket, path = state
        match node:
            case _ if not socket.is_output:
                return ((source, output, path) for source, output in fed.get(socket, ()))
            case _ if node.mute:
                return ((node, output, path) for link in node.internal_links if link.to_socket == socket for output in option.of_optional(link.from_socket).to_list())
            case bpy.types.ShaderNodeGroup(node_tree=tree) if tree is not None:
                return ((output, inner, (*path, node)) for output in active_output(tree).to_option().to_list() for inner in output.inputs if inner.identifier == socket.identifier)
            case bpy.types.NodeGroupInput() if path:
                return ((path[-1], outer, path[:-1]) for outer in path[-1].inputs if outer.identifier == socket.identifier)
            case _:
                return ((node, inner, path) for inner in node.inputs)

    states = reached(((output, socket, ()) for tree in roots for output in option.of_optional(tree.get_output_node("CYCLES")).to_list() for socket in output.inputs), expanded)
    found = dict.fromkeys(
        strength
        for node, socket, _ in states
        if socket.is_output and not node.mute
        for identifier in option.of_optional(emitted.get(type(node))).to_list()
        for strength in socket_at(node.inputs, identifier).to_option().to_list()
        if isinstance(strength, bpy.types.NodeSocketFloat) and (strength in fed or strength.default_value > 0.0)
    )
    return tuple((strength, strength in fed) for strength in found)


def emitting(item: bpy.types.Object) -> bool:
    """Returns whether object is a light or has an emitting material."""
    return isinstance(item.data, bpy.types.Light) or any(strengths(slot.material) for slot in item.material_slots if slot.material is not None)


def emitters(owner: bpy.types.Scene | bpy.types.ViewLayer | bpy.types.Object) -> tuple[bpy.types.Object, ...]:
    """Returns emitting objects of scene, view layer, or one object in owner order."""
    return tuple(item for item in (owner.objects if isinstance(owner, bpy.types.Scene | bpy.types.ViewLayer) else (owner,)) if emitting(item))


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


def lit(record: MeshLight, item: bpy.types.Object, identity: Identity) -> Outcome[None]:
    """Writes mesh light quad, material graph, slot, and ray visibility from mesh light values.

    Args:
        record: Mesh light values of the stored group or the add operator.
        item: Owned mesh light object.
        identity: Identity marking material and nodes.

    Returns:
        `Ok` once written, or graph, sampling, and object faults.
    """
    half, filtered = record.size / 2.0, (*record.color[:], 1.0)
    blackbody = Expr(kind=bpy.types.ShaderNodeBlackbody, inputs=(("Temperature", record.temperature),), socket="Color", socket_type=bpy.types.NodeSocketColor)
    falloff = Expr(kind=bpy.types.ShaderNodeLightFalloff, inputs=(("Strength", record.strength),), socket="Constant")
    emission = Expr(
        kind=bpy.types.ShaderNodeEmission,
        inputs=(("Color", mixed(1.0, blackbody, filtered, blend="MULTIPLY") if record.use_temperature else filtered), ("Strength", falloff if record.constant else record.strength)),
        socket="Emission",
    )
    sides = Expr(
        kind=bpy.types.ShaderNodeMixShader,
        inputs=(("Fac", Expr(kind=bpy.types.ShaderNodeNewGeometry, socket="Backfacing")), ("Shader", emission), ("Shader_001", Expr(kind=bpy.types.ShaderNodeBsdfTransparent, socket="BSDF"))),
        socket="Shader",
    )
    visibility = Snapshot.of(bpy.types.Object, {("visible_camera",): record.camera, ("visible_shadow",): False, ("show_wire",): True, ("show_all_edges",): True})
    vertices = Descriptor.quantized(VERTEX, numpy.array(((-half, -half, 0.0), (-half, half, 0.0), (half, half, 0.0), (half, -half, 0.0)), dtype=numpy.float64))

    def built() -> Outcome[bpy.types.Material]:
        return kept_block(catch(bpy.data.materials.new, exception=RuntimeError)(item.name).map_error(partial(Fault.of, HostReason.REFUSED, f"{item.name} material")), emptied)

    return (
        typed(bpy.types.Mesh, f"{item!r}.data", item.data)
        .bind(
            lambda mesh: joined(
                lambda lowered_graph, verts: shaped(mesh, verts, numpy.arange(4).reshape(1, 4)).map(lambda _: lowered_graph),
                lowered(bpy.types.ShaderNodeTree, Expr(kind=bpy.types.ShaderNodeOutputMaterial, inputs=(("Surface", sides if record.single_sided else emission),), members={"is_active_output": True})),
                vertices,
            )
        )
        .bind(
            lambda wanted: MeshLights.material.made(
                identity,
                built,
                of=Some(item),
                filled=lambda material: (
                    paired(
                        tree_of(material).bind(lambda tree: nodes_reconciled(wanted, tree, identity)), written(material, ("cycles", "emission_sampling"), "FRONT" if record.single_sided else "AUTO")
                    )
                    .bind(lambda _: reconciled(ObjectState(material_slots=Some((Snapshot.of(bpy.types.MaterialSlot, {("material",): IdName.of(material)}),)), values=Some(visibility)), item, ()))
                    .map(lambda _: material)
                ),
            )
        )
        .map(lambda _: None)
    )


# --- [COMPOSITION] ----------------------------------------------------------------------


@Operator.of(MeshLight)
def mesh_light_add(call: Call[MeshLight]) -> Outcome[Done]:
    """Adds an emissive square at the 3D cursor."""
    record, identity = call.properties, call.identity

    def made(scene: bpy.types.Scene, collection: bpy.types.Collection) -> Outcome[bpy.types.Object]:

        def configured(item: bpy.types.Object) -> Outcome[bpy.types.Object]:
            return (
                MeshLights.attachment
                .bound(identity)
                .bind(lambda attached: Snapshot.capture(record).bind(lambda held: msgspec.structs.replace(held, struct=MeshLight.__name__).apply(attached.struct(item)).outcome))
                .bind(lambda _: reconciled(ObjectState(placement=Some(scene.cursor.matrix)), item, ()))
                .bind(lambda _: lit(record, item, identity))
                .map(lambda _: item)
            )

        return kept_block(
            catch(bpy.data.meshes.new, exception=RuntimeError)("Mesh Light").map_error(partial(Fault.of, HostReason.REFUSED, "Mesh Light mesh")),
            lambda mesh: MeshLights.light.made(identity, lambda: spawned("Mesh Light", Some(mesh), collection), filled=configured),
        )

    return joined(made, rooted(bpy.types.Scene, call.context), rooted(bpy.types.Collection, call.context)).map(lambda item: Done(notes=(("INFO", f"Added {item.name}"),)))


@Operator.of(Empty)
def light_solo(call: Call[Empty]) -> Outcome[Answer]:
    """Hides every other scene emitter, storing visibility for unsolo."""
    match paired(paired(rooted(bpy.types.ViewLayer, call.context).bind(active_object), rooted(bpy.types.Scene, call.context)), LightList.solo.bound(call.identity)):
        case Ok(((chosen_item, scene), solo)):
            reached_items = frozenset(emitters(scene))
            rows = tuple((item, solo.struct(item)) for item in scene.objects if item in reached_items or solo.stored(item))
            restoring = tuple(item for item, held in rows if held.hidden and (item == chosen_item or item not in reached_items))
            hiding = tuple(item for item, held in rows if item in reached_items and item != chosen_item and not held.hidden)
            hidden = shown_state(render=False, viewport=False)
            return (
                accumulated((
                    *(restored_visibility(item, solo) for item in restoring),
                    *(
                        assigned(solo.struct(item), {("hidden",): True, ("render",): not item.hide_render, ("viewport",): not item.hide_viewport}).bind(lambda _: hidden.apply(item).outcome)
                        for item in hiding
                    ),
                )).map(lambda _: Done())
                if restoring or hiding
                else Ok(Unchanged(reason="Solo hides every other emitter"))
            )
        case Error(faults):
            return Error(faults)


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
    return (
        chosen(call.properties)
        .bind(lambda scope: scope.owners(call.context))
        .map(lambda reached_owners: tuple(dict.fromkeys(item for owner in reached_owners for item in emitters(owner))))
        .bind(
            lambda items: answered(
                Applied.join((
                    *(
                        Snapshot.of(
                            type(light),
                            {("energy",): light.energy * factor, **({("exposure",): light.exposure + exposure_delta} if exposure_delta != 0.0 else {}), **colored},
                        ).apply(light)
                        for light in dict.fromkeys(item.data for item in items if isinstance(item.data, bpy.types.PointLight | bpy.types.SpotLight | bpy.types.AreaLight | bpy.types.SunLight))
                    ),
                    *(
                        Snapshot.of(type(socket), {("default_value",): socket.default_value * factor}).apply(socket)
                        for socket in dict.fromkeys(
                            socket
                            for material in dict.fromkeys(slot.material for item in items for slot in item.material_slots if slot.material is not None)
                            for socket, linked in strengths(material)
                            if not linked
                        )
                    ),
                )),
                "No light or unlinked emission strength in scope takes a new value",
            )
        )
    )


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

__all__ = [
    "EXPOSURE",
    "TEMPERATURE",
    "Bulk",
    "Emissives",
    "LightList",
    "MeshLight",
    "MeshLights",
    "Solo",
    "emissives_select",
    "emitters",
    "emitting",
    "light_bulk",
    "light_solo",
    "light_unsolo",
    "mesh_light_add",
    "picked",
    "strengths",
]
