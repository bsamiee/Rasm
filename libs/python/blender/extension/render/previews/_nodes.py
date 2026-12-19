"""Isolated geometry and field renders for node thumbnails."""

from contextlib import ExitStack
from functools import partial, reduce
import itertools
from typing import Final

import bpy
from expression import NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
from mathutils import Vector
import msgspec
import PyOpenColorIO

from rasm.records.faults import accumulated, Fault, joined, Outcome, Reason

from ...data.ids.ownership import Ownership, Saved
from ...data.lifecycle.identity import Identity
from ...data.rna.descriptors import Descriptor, written
from ...errors import HostReason
from ...nodes import expressions
from ...nodes.graph import Graph, Members
from ...nodes.reconcile import reconciled
from ...nodes.sockets import socket_at
from ...nodes.terms import Expr
from ...nodes.trees import active_output, created, endpoints, group_tree, Holder, linked_sockets, tree_of
from ...scene.materials import Clay, shaded
from ..color.spaces import viewed
from ..outputs.results import intermediate
from ._targets import PreviewTarget, RenderKind
from .capture import Readback
from .runtime import PreviewLighting, PreviewScene, Staging

# --- [CONSTANTS] ------------------------------------------------------------------------

CLAY: Final = Ownership(kind=bpy.types.Material, key="preview_clay", saved=Saved.NEVER)
SWATCH: Final = Ownership(kind=bpy.types.Material, key="preview_swatch", saved=Saved.NEVER)

CLAY_AIM: Final = Vector((0.3, -0.6, 0.9)).normalized().to_track_quat("Z", "Y").to_euler()

# --- [OPERATIONS] -----------------------------------------------------------------------


def lighting_for(kind: RenderKind, requested: PreviewLighting) -> PreviewLighting:
    """Returns field lighting or clay's fixed ambient strength and key light."""
    return msgspec.structs.replace(requested, strength=0.25, key=4.0, aim=(CLAY_AIM.x, CLAY_AIM.y, CLAY_AIM.z)) if kind is RenderKind.GEOMETRY_CLAY else requested


def node_named(tree: bpy.types.NodeTree, name: str) -> Outcome[bpy.types.Node]:
    """Reads one native node, retaining its missing-key cause."""
    return option.of_optional(tree.nodes.get(name)).to_result_with(partial(Fault.of, Reason.ABSENT, tree.nodes, member=name))


def copied_block[T: bpy.types.ID](identity: Identity, block: T, copies: ExitStack) -> Outcome[T]:
    """Copies a block under the preview route ownership for the copies' scope."""
    refused = partial(Fault.of, HostReason.REFUSED, block)

    def built() -> Outcome[T]:
        return catch(block.copy, exception=RuntimeError)().map_error(refused).bind(lambda copied: option.of_optional(copied).to_result_with(refused))

    return Ownership(kind=type(block), key="preview_route", saved=Saved.NEVER, single=False).made(identity, built, scope=Some(copies))


def rendered(identity: Identity, preview: PreviewScene, target: PreviewTarget, size: int, lighting: PreviewLighting, world: Graph) -> Outcome[Readback]:
    """Renders a geometry or field target through routed copies in the preview scene, formed through the scene view."""
    editor = target.editor
    aov = Some(identity.identifier(PreviewScene.value)) if target.valued else NOTHING

    def staged(scene: bpy.types.Scene, **changes: object) -> Staging:
        return msgspec.structs.replace(Staging(source=scene, input=(size, size), world=world, sun=lighting.sun), **changes)

    def swatched() -> Outcome[bpy.types.Material]:
        def graph(source: bpy.types.Node, name: Option[str]) -> Outcome[Graph]:
            own: Members = {member.path: member.read(source) for member in Descriptor.saved(source, lambda prop: not prop.is_readonly and prop.identifier not in bpy.types.Node.bl_rna.properties)}
            coordinates = Expr(kind=bpy.types.ShaderNodeTexCoord, socket="Generated", socket_type=bpy.types.NodeSocketVector, key=Some("coordinates"))
            inputs = tuple(
                (item.identifier, coordinates if item.type == "VECTOR" else found.read(item))
                for item in source.inputs
                if not item.is_linked
                for found in Descriptor.resolve(item, ("default_value",), bpy.types.Property).to_option().to_list()
            )
            field = Expr(kind=type(source), inputs=inputs, members=own, socket=target.socket, key=Some("field"))
            emission = Expr(kind=bpy.types.ShaderNodeEmission, inputs=(("Color", field),), socket="Emission", key=Some("emission"))
            roots = (
                Expr(kind=bpy.types.ShaderNodeOutputMaterial, inputs=(("Surface", emission),), members={"target": "ALL"}, key=Some("output")),
                *(Expr(kind=bpy.types.ShaderNodeOutputAOV, inputs=(("Value", field),), members={"aov_name": held}, key=Some("aov")) for held in name.to_list()),
            )
            return expressions.lowered(bpy.types.ShaderNodeTree, *roots)

        found: Outcome[bpy.types.Node] = (
            editor.held().bind(lambda root: editor.tree(root).to_result_with(partial(Fault.of, Reason.ABSENT, editor, member=target.node))).bind(lambda tree: node_named(tree, target.node))
        )
        material = SWATCH.created(identity, bpy.data.materials.new, "Swatch")
        return joined(lambda node, mat: joined(lambda graphed, tree: reconciled(graphed, tree, identity), graph(node, aov), tree_of(mat)).map(lambda _: mat), found, material)

    def routed[H: Holder](holder: H, copies: ExitStack) -> Outcome[tuple[H, bpy.types.NodeSocket]]:
        def exposed(inner: bpy.types.NodeTree, source: bpy.types.NodeSocket) -> Outcome[str]:
            return (
                active_output(inner)
                .bind(lambda output: socket_at(output.inputs, "__extend__"))
                .bind(lambda extend: linked_sockets(inner, source, extend, handle_dynamic_sockets=True))
                .map(lambda link: endpoints(link)[3].identifier)
            )

        def entered(node: bpy.types.Node) -> Outcome[bpy.types.NodeTree]:
            group = group_tree(node).to_result_with(partial(Fault.of, Reason.ABSENT, node, member=bpy.types.NodeTree))
            return group.bind(lambda inner: copied_block(identity, inner, copies)).bind(lambda inner: written(node, ("node_tree",), inner).map(lambda _: inner))

        def outward(tree: bpy.types.NodeTree) -> Outcome[bpy.types.NodeSocket]:
            return reduce(
                lambda held, name: held.bind(lambda state: node_named(state[0], name).bind(lambda node: entered(node).map(lambda inner: (inner, ((node, inner), *state[1]))))),
                target.editor.groups,
                Ok((tree, ())),
            ).bind(
                lambda state: reduce(
                    lambda source, parent: source.bind(lambda socket: exposed(parent[1], socket).bind(lambda identifier: socket_at(parent[0].outputs, identifier))),
                    state[1],
                    node_named(state[0], target.node).bind(lambda node: socket_at(node.outputs, target.socket)),
                )
            )

        return copied_block(identity, holder, copies).bind(lambda copy: tree_of(copy).bind(outward).map(lambda socket: (copy, socket)))

    def clayed(copies: ExitStack) -> Outcome[bpy.types.Object]:
        def material_set(group: bpy.types.NodeTree, upstream: bpy.types.NodeSocket, material: bpy.types.Material) -> Outcome[None]:
            def connected(output: bpy.types.NodeGroupOutput, node: bpy.types.Node) -> Outcome[None]:
                return accumulated((
                    socket_at(node.inputs, "Geometry").bind(lambda socket: linked_sockets(group, upstream, socket)),
                    socket_at(node.outputs, "Geometry").bind(lambda socket: linked_sockets(group, socket, output.inputs[0])),
                    socket_at(node.inputs, "Material").bind(lambda socket: written(socket, ("default_value",), material)),
                )).map(lambda _: None)

            return joined(connected, active_output(group), created(group, bpy.types.GeometryNodeSetMaterial))

        def prepared(source: bpy.types.Object, held: tuple[Holder, bpy.types.NodeSocket], material: bpy.types.Material) -> Outcome[bpy.types.Object]:
            holder, socket = held
            return joined(
                lambda group, copied: accumulated((
                    written(copied, ("hide_render",), value=False),
                    written(copied, ("hide_viewport",), value=False),
                    written(modifier := copied.modifiers[editor.modifier], ("node_group",), group),
                    written(modifier, ("show_viewport",), value=True),
                    written(modifier, ("show_render",), value=True),
                    *(
                        written(later, (member,), value=False)
                        for later in itertools.dropwhile(lambda modifier: modifier.name != editor.modifier, copied.modifiers)
                        if later.name != editor.modifier
                        for member in ("show_viewport", "show_render")
                    ),
                    material_set(group, socket, material),
                )).map(lambda _: copied),
                tree_of(holder),
                copied_block(identity, source, copies),
            )

        clay = CLAY.created(identity, bpy.data.materials.new, "Clay").bind(lambda mat: shaded(mat, Clay(), identity))
        return joined(prepared, editor.item.resolve(), editor.held().bind(lambda group: routed(group, copies)), clay)

    def sourced(scene: bpy.types.Scene) -> Outcome[Readback]:
        with intermediate(identity, scene), ExitStack() as copies:
            match target.kind:
                case RenderKind.GEOMETRY_CLAY:
                    staging = clayed(copies).map(lambda subject: staged(scene, viewpoint=subject))
                case RenderKind.FIELD_SWATCH:
                    staging = swatched().map(lambda material: staged(scene, material=Some(material), surface=Some(lighting.surface), value=target.valued))
            return staging.bind(lambda desired: preview.rendered(identity, desired)).bind(lambda readback: readback.formed(viewed(scene), PyOpenColorIO.GetCurrentConfig()))

    return editor.scene.resolve().bind(sourced)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CLAY", "SWATCH", "lighting_for", "rendered"]
