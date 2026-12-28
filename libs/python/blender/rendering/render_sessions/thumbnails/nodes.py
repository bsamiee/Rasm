"""Isolated geometry and field renders for node thumbnails."""

from contextlib import ExitStack
from functools import partial, reduce
import itertools
from typing import Final

import bpy
from expression import NOTHING, Ok, option, Some
from expression.extra.result import catch
from mathutils import Vector
import msgspec

from rasm.addons.lifecycle.identity import Identity
from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.writes import assigned, written
from rasm.materials.overrides import Clay, shaded
from rasm.nodes.expressions.lowering import lower_expressions
from rasm.nodes.expressions.terms import Expr
from rasm.nodes.graphs.topology import Graph, Members
from rasm.nodes.interfaces.sockets import socket_at
from rasm.nodes.trees.editing import active_output, created, group_set, group_tree, tree_of
from rasm.nodes.trees.links import endpoints, linked_sockets
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.render_sessions.capture.results import intermediate
from rasm.render_sessions.previews.capture import Readback
from rasm.render_sessions.previews.compositor import Staging
from rasm.render_sessions.previews.lighting import PreviewLighting
from rasm.render_sessions.previews.runtime import PreviewScene
from rasm.render_sessions.thumbnails.targets import PreviewTarget, RenderKind

# --- [VALUES] ---------------------------------------------------------------------------

CLAY: Final = Ownership(kind=bpy.types.Material, key="preview_clay", persistence=Persistence.RUNTIME)
SWATCH: Final = Ownership(kind=bpy.types.Material, key="preview_swatch", persistence=Persistence.RUNTIME)

CLAY_AIM: Final = Vector((0.3, -0.6, 0.9)).normalized().to_track_quat("Z", "Y").to_euler()

# --- [OPERATIONS] -----------------------------------------------------------------------


def lighting_for(kind: RenderKind, requested: PreviewLighting) -> PreviewLighting:
    """Returns field lighting or clay's fixed ambient strength and key light."""
    return msgspec.structs.replace(requested, strength=0.25, key=4.0, aim=(CLAY_AIM.x, CLAY_AIM.y, CLAY_AIM.z)) if kind is RenderKind.GEOMETRY_CLAY else requested


def _node(tree: bpy.types.NodeTree, name: str) -> Outcome[bpy.types.Node]:
    """Reads one native node, retaining its missing-key cause."""
    return option.of_optional(tree.nodes.get(name)).to_result_with(partial(Fault.of, Reason.ABSENT, tree.nodes, member=name))


def _copied[T: bpy.types.ID](identity: Identity, block: T, copies: ExitStack) -> Outcome[T]:
    """Copies a block under the preview route ownership for the copies' scope."""
    refused = partial(Fault.of, BlenderReason.REFUSED, block)

    def built() -> Outcome[T]:
        return catch(block.copy, exception=RuntimeError)().map_error(refused).bind(lambda copied: option.of_optional(copied).to_result_with(refused))

    return Ownership(kind=type(block), key="preview_route", persistence=Persistence.RUNTIME, single=False).acquire(identity.manifest.id, built, scope=Some(copies))


def rendered(identity: Identity, preview: PreviewScene, target: PreviewTarget, size: int, lighting: PreviewLighting, world: Graph) -> Outcome[Readback]:
    """Renders a geometry or field target through routed copies in the preview scene."""

    def sourced(scene: bpy.types.Scene) -> Outcome[Readback]:
        with intermediate(identity, scene), ExitStack() as copies:
            base = Staging(source=scene, input=(size, size), world=world, sun=lighting.sun)
            match target.kind:
                case RenderKind.GEOMETRY_CLAY:
                    staging = _clayed(identity, copies, target).map(lambda subject: msgspec.structs.replace(base, viewpoint=subject))
                case RenderKind.FIELD_SWATCH:
                    staging = _swatched(identity, target).map(lambda material: msgspec.structs.replace(base, material=Some(material), surface=Some(lighting.surface), value=target.valued))
            return staging.bind(lambda desired: preview.rendered(identity, desired))

    return target.editor.scene.resolve().bind(sourced)


def _swatched(identity: Identity, target: PreviewTarget) -> Outcome[bpy.types.Material]:
    editor = target.editor
    aov = Some(identity.identifier(PreviewScene.value)) if target.valued else NOTHING

    def graph(source: bpy.types.Node) -> Outcome[Graph]:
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
        return lower_expressions(
            bpy.types.ShaderNodeTree,
            Expr(kind=bpy.types.ShaderNodeOutputMaterial, inputs=(("Surface", emission),), members={"target": "ALL"}, key=Some("output")),
            *(Expr(kind=bpy.types.ShaderNodeOutputAOV, inputs=(("Value", field),), members={"aov_name": name}, key=Some("aov")) for name in aov.to_list()),
        )

    desired = editor.held().bind(lambda root: editor.tree(root).to_result_with(partial(Fault.of, Reason.ABSENT, editor, member=target.node))).bind(partial(_node, name=target.node)).bind(graph)
    return combined(SWATCH.acquire(identity.manifest.id, lambda: bpy_call("Swatch", bpy.data.materials.new, "Swatch")), desired).bind(
        lambda material, graph: tree_of(material).bind(lambda tree: reconcile_tree(graph, tree, identity.manifest.id)).map(lambda _: material)
    )


def _clayed(identity: Identity, copies: ExitStack, target: PreviewTarget) -> Outcome[bpy.types.Object]:
    editor = target.editor

    def material_set(group: bpy.types.NodeTree, upstream: bpy.types.NodeSocket, material: bpy.types.Material) -> Outcome[None]:
        def connected(output: bpy.types.NodeGroupOutput, node: bpy.types.Node) -> Outcome[None]:
            return accumulated((
                socket_at(node.inputs, "Geometry").bind(lambda socket: linked_sockets(group, upstream, socket)),
                socket_at(node.outputs, "Geometry").bind(lambda socket: linked_sockets(group, socket, output.inputs[0])),
                socket_at(node.inputs, "Material").bind(lambda socket: written(socket, ("default_value",), material)),
            )).map(lambda _: None)

        return combined(active_output(group), created(group, bpy.types.GeometryNodeSetMaterial)).bind(connected)

    def prepared(copied: bpy.types.Object, group: bpy.types.NodeTree, material: bpy.types.Material) -> Outcome[bpy.types.Object]:
        modifiers = copied.modifiers
        modifier = modifiers[editor.modifier]
        return accumulated((
            assigned(copied, {("hide_render",): False, ("hide_viewport",): False}),
            written(modifier, ("node_group",), group),
            assigned(modifier, {("show_viewport",): True, ("show_render",): True}),
            *(assigned(later, {("show_viewport",): False, ("show_render",): False}) for later in itertools.islice(modifiers, modifiers.find(editor.modifier) + 1, None)),
            _exposed(identity, copies, target, group).bind(lambda socket: material_set(group, socket, material)),
        )).map(lambda _: copied)

    clay = CLAY.acquire(identity.manifest.id, lambda: bpy_call("Clay", bpy.data.materials.new, "Clay")).bind(lambda mat: shaded(mat, Clay(), identity))
    return combined(editor.item.resolve().bind(lambda item: _copied(identity, item, copies)), editor.held().bind(lambda tree: _copied(identity, tree, copies)), clay).bind(prepared)


def _exposed(identity: Identity, copies: ExitStack, target: PreviewTarget, root: bpy.types.NodeTree) -> Outcome[bpy.types.NodeSocket]:
    def descended(state: tuple[bpy.types.NodeTree, tuple[bpy.types.Node, ...]], name: str) -> Outcome[tuple[bpy.types.NodeTree, tuple[bpy.types.Node, ...]]]:
        tree, parents = state

        def entered(node: bpy.types.Node) -> Outcome[tuple[bpy.types.NodeTree, tuple[bpy.types.Node, ...]]]:
            return (
                group_tree(node)
                .to_result_with(partial(Fault.of, Reason.ABSENT, node, member=bpy.types.NodeTree))
                .bind(lambda inner: _copied(identity, inner, copies))
                .bind(lambda inner: group_set(node, inner).map(lambda _: (inner, (node, *parents))))
            )

        return _node(tree, name).bind(entered)

    def lifted(source: bpy.types.NodeSocket, parent: bpy.types.Node) -> Outcome[bpy.types.NodeSocket]:
        def linked(tree: bpy.types.NodeTree) -> Outcome[bpy.types.NodeSocket]:
            return (
                active_output(tree)
                .bind(lambda output: socket_at(output.inputs, "__extend__"))
                .bind(lambda socket: linked_sockets(tree, source, socket, handle_dynamic_sockets=True))
                .bind(lambda link: socket_at(parent.outputs, endpoints(link)[3].identifier))
            )

        return group_tree(parent).to_result_with(partial(Fault.of, Reason.ABSENT, parent, member=bpy.types.NodeTree)).bind(linked)

    def outward(state: tuple[bpy.types.NodeTree, tuple[bpy.types.Node, ...]]) -> Outcome[bpy.types.NodeSocket]:
        tree, parents = state
        source = _node(tree, target.node).bind(lambda node: socket_at(node.outputs, target.socket))
        return reduce(lambda held, parent: held.bind(partial(lifted, parent=parent)), parents, source)

    initial: Outcome[tuple[bpy.types.NodeTree, tuple[bpy.types.Node, ...]]] = Ok((root, ()))
    return reduce(lambda held, name: held.bind(partial(descended, name=name)), target.editor.groups, initial).bind(outward)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
