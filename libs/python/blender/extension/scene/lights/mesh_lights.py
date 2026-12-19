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

from rasm.records.faults import Fault, joined, Outcome, paired, typed
from rasm.records.fields import Retention

from ...commands.operators import Call, Done, Operator
from ...data.ids.ids import Handle, IdName
from ...data.ids.ownership import kept_block, Ownership, Saved
from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import acquired_rows, Acquisitions
from ...data.rna.descriptors import Descriptor, written
from ...data.rna.paths import rooted, subclass
from ...data.rna.properties import reconciling
from ...data.rna.snapshots import Snapshot
from ...errors import HostReason
from ...nodes import reconcile
from ...nodes.expressions import lowered
from ...nodes.terms import Expr, mixed
from ...nodes.trees import emptied, tree_of
from ...settings.attachments import Attachment
from ...ui.elements.menus import Append
from ...ui.layout.members import Member
from ...ui.layout.rows import OperatorButton
from ...ui.layout.sections import Section
from ...ui.layout.stores import Store
from ..objects import ObjectState, reconciled, shaped, spawned, VERTEX
from .photometry import TEMPERATURE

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

    def acquisitions(self, _identity: Identity) -> Outcome[Acquisitions]:
        """Returns attachment, ownerships, add operator, its Add Light menu entry, and section."""
        return subclass(bpy.types.Menu, VIEW3D_MT_light_add.__name__).map(
            lambda menu: (self.attachment, self.light, self.material, Append(target=menu, rows=(OperatorButton(target=mesh_light_add),)), *acquired_rows((self.section(),)))
        )

    def section(self) -> Section:
        """Returns mesh light section of active object."""
        return Section(key="mesh_light", store=Some(Store(attachment=MeshLights.attachment, host=Some(Member(root=bpy.types.LayerObjects, path=("active",))), retention=self.retention)))


# --- [OPERATIONS] -----------------------------------------------------------------------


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
                        tree_of(material).bind(lambda tree: reconcile.reconciled(wanted, tree, identity)),
                        written(material, ("cycles", "emission_sampling"), "FRONT" if record.single_sided else "AUTO"),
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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MeshLight", "MeshLights", "mesh_light_add"]
