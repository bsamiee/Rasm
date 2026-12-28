"""Owned emissive mesh lights, shader assembly, and add-light integration."""

from collections.abc import Callable
from functools import partial
from typing import Annotated, ClassVar

from bl_ui.space_view3d import VIEW3D_MT_light_add
import bpy
from expression import NOTHING, Option, Some
from expression.extra.result import catch
from mathutils import Color
import msgspec
import numpy

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Operator
from rasm.addons.commands.results import Done
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import acquired_rows, Acquisitions
from rasm.addons.registration.forms import reconciling
from rasm.addons.settings.attachments import Attachment
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.blocks import build_id
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.ids.references import IdName, IdReference
from rasm.datablocks.rna.limits import storable_floats
from rasm.datablocks.rna.structs import bpy_type, context_member
from rasm.datablocks.rna.writes import written
from rasm.datablocks.snapshots.records import Snapshot
from rasm.editors.elements.menus import Append
from rasm.editors.layout.buttons import OperatorButton
from rasm.editors.layout.members import Member
from rasm.editors.layout.sections import Section
from rasm.editors.layout.stores import Store
from rasm.nodes.expressions.lowering import lower_expressions
from rasm.nodes.expressions.terms import Expr, mixed
from rasm.nodes.trees.editing import emptied, tree_of
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.records.faults import combined, Fault, Outcome, typed
from rasm.records.history import Retention
from rasm.scene_editing.lights.photometry import TEMPERATURE
from rasm.scene_editing.objects.creation import spawned
from rasm.scene_editing.objects.geometry import shaped, VERTEX
from rasm.scene_editing.objects.state import ObjectState

# --- [TYPES] ----------------------------------------------------------------------------


class MeshLight(bpy.types.PropertyGroup):
    """Rectangular mesh emitter with independent width and aspect."""

    size: Annotated[float, bpy.props.FloatProperty(name="Width", description="Emitter width", subtype="DISTANCE", min=0.0, soft_min=0.05, soft_max=5.0, default=1.0)]
    aspect: Annotated[float, bpy.props.FloatProperty(name="Aspect", description="Width divided by height", min=0.001, default=1.0)]
    strength: Annotated[float, bpy.props.FloatProperty(name="Strength", description="Emission strength", min=0.0, soft_max=100.0, default=1.0)]
    color: Annotated[Color, bpy.props.FloatVectorProperty(name="Color", description="Emission filter", subtype="COLOR", size=3, default=(1.0, 1.0, 1.0))]
    use_temperature: Annotated[bool, bpy.props.BoolProperty(name="Blackbody", description="Filter a blackbody color", default=True)]
    temperature: Annotated[float, TEMPERATURE]
    single_sided: Annotated[bool, bpy.props.BoolProperty(name="Single Sided", description="Front face alone emits", default=True)]
    constant: Annotated[bool, bpy.props.BoolProperty(name="Constant Falloff", description="Strength equal at every distance")]
    camera: Annotated[bool, bpy.props.BoolProperty(name="Camera", description="Visible to camera")]


class MeshLights(msgspec.Struct, frozen=True, kw_only=True):
    """Mesh light attachment, add operator, and section."""

    retention: Option[Callable[[Identity], Outcome[Retention]]] = NOTHING

    @staticmethod
    def reshaped(light: IdReference[bpy.types.Object], identity: Identity) -> Outcome[Option[str]]:
        """Refresh a mesh light from its stored settings after a deferred edit."""
        return light.resolve().bind(lambda item: MeshLights.attachment.read(identity, item).bind(lambda group: lit(group, item, identity))).map(lambda _: NOTHING)

    attachment: ClassVar[Attachment[MeshLight]] = Attachment(key="mesh_light", form=MeshLight, owner=bpy.types.Object, changed=Some(partial(reconciling, bpy.types.Object, reshaped)))
    light: ClassVar[Ownership[bpy.types.Object]] = Ownership(kind=bpy.types.Object, key="mesh_light", persistence=Persistence.USED, single=False)
    material: ClassVar[Ownership[bpy.types.Material]] = Ownership(kind=bpy.types.Material, key="mesh_light", persistence=Persistence.USED)

    def acquisitions(self, _identity: Identity) -> Outcome[Acquisitions]:
        """Returns attachment, ownerships, add operator, its Add Light menu entry, and section."""
        return bpy_type(bpy.types.Menu, VIEW3D_MT_light_add.__name__).map(
            lambda menu: (self.attachment, self.light, self.material, Append(target=menu, rows=(OperatorButton(target=mesh_light_add),)), *acquired_rows((self.section(),)))
        )

    def section(self) -> Section:
        """Returns mesh light section of active object."""
        return Section(key="mesh_light", store=Some(Store(attachment=MeshLights.attachment, host=Some(Member(root=bpy.types.LayerObjects, path=("active",))), retention=self.retention)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def lit(record: MeshLight, item: bpy.types.Object, identity: Identity) -> Outcome[None]:
    """Reconciles emitter geometry, material, and ray visibility."""
    half, filtered = record.size / 2.0, (*record.color[:], 1.0)
    tint = (
        mixed(1.0, Expr(kind=bpy.types.ShaderNodeBlackbody, inputs=(("Temperature", record.temperature),), socket="Color", socket_type=bpy.types.NodeSocketColor), filtered, blend="MULTIPLY")
        if record.use_temperature
        else filtered
    )
    strength = Expr(kind=bpy.types.ShaderNodeLightFalloff, inputs=(("Strength", record.strength),), socket="Constant") if record.constant else record.strength
    emission = Expr(kind=bpy.types.ShaderNodeEmission, inputs=(("Color", tint), ("Strength", strength)), socket="Emission")
    surface = (
        Expr(
            kind=bpy.types.ShaderNodeMixShader,
            inputs=(("Fac", Expr(kind=bpy.types.ShaderNodeNewGeometry, socket="Backfacing")), ("Shader", emission), ("Shader_001", Expr(kind=bpy.types.ShaderNodeBsdfTransparent, socket="BSDF"))),
            socket="Shader",
        )
        if record.single_sided
        else emission
    )
    visibility = Snapshot.of(bpy.types.Object, {("visible_camera",): record.camera, ("visible_shadow",): False, ("show_wire",): True, ("show_all_edges",): True})
    vertices = storable_floats(VERTEX, numpy.array((half, half / record.aspect, 0.0)) * ((-1, -1, 0), (-1, 1, 0), (1, 1, 0), (1, -1, 0)))

    def built() -> Outcome[bpy.types.Material]:
        return build_id(catch(bpy.data.materials.new, exception=RuntimeError)(item.name).map_error(partial(Fault.of, BlenderReason.REFUSED, f"{item.name} material")), emptied)

    return (
        typed(bpy.types.Mesh, f"{item!r}.data", item.data)
        .bind(
            lambda mesh: combined(
                lower_expressions(bpy.types.ShaderNodeTree, Expr(kind=bpy.types.ShaderNodeOutputMaterial, inputs=(("Surface", surface),), members={"is_active_output": True})), vertices
            ).bind(lambda lowered_graph, verts: shaped(mesh, verts, (range(len(verts)),)).map(lambda _: lowered_graph))
        )
        .bind(
            lambda wanted: MeshLights.material.acquire(
                identity.manifest.id,
                built,
                source=Some(item),
                filled=lambda material: (
                    combined(
                        tree_of(material).bind(lambda tree: reconcile_tree(wanted, tree, identity.manifest.id)),
                        written(material, ("cycles", "emission_sampling"), "FRONT" if record.single_sided else "AUTO"),
                    )
                    .bind(lambda *_: ObjectState(material_slots=Some((Snapshot.of(bpy.types.MaterialSlot, {("material",): IdName.of(material)}),)), values=Some(visibility)).apply(item))
                    .map(lambda _: material)
                ),
            )
        )
        .map(lambda _: None)
    )


@Operator.of(MeshLight)
def mesh_light_add(call: Call[MeshLight]) -> Outcome[Done]:
    """Adds a mesh emitter at the 3D cursor."""
    record, identity = call.properties, call.identity

    def configured(scene: bpy.types.Scene, item: bpy.types.Object) -> Outcome[bpy.types.Object]:
        return (
            MeshLights.attachment
            .bound(identity)
            .bind(lambda attached: Snapshot.capture(record).bind(lambda held: msgspec.structs.replace(held, struct=MeshLight.__name__).apply(attached.struct(item)).outcome))
            .bind(lambda _: ObjectState(placement=Some(scene.cursor.matrix)).apply(item))
            .bind(lambda _: lit(record, item, identity))
            .map(lambda _: item)
        )

    def made(scene: bpy.types.Scene, collection: bpy.types.Collection) -> Outcome[bpy.types.Object]:
        name = "Mesh Light"
        return build_id(
            catch(bpy.data.meshes.new, exception=RuntimeError)(name).map_error(partial(Fault.of, BlenderReason.REFUSED, name)),
            lambda mesh: MeshLights.light.acquire(identity.manifest.id, lambda: spawned(name, mesh, collection), filled=partial(configured, scene)),
        )

    return combined(context_member(call.context, bpy.types.Scene), context_member(call.context, bpy.types.Collection)).bind(made).map(lambda item: Done(notes=(("INFO", f"Added {item.name}"),)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MeshLight", "MeshLights"]
