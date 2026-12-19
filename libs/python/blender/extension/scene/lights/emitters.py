"""Emitter discovery through active Cycles output and nested shader trees."""

from collections.abc import Iterable

import bpy
from expression import option

from rasm.records.trees import reached

from ...nodes.sockets import socket_at
from ...nodes.trees import active_output, feeds, nested

# --- [OPERATIONS] -----------------------------------------------------------------------


def strengths(material: bpy.types.Material) -> tuple[tuple[bpy.types.NodeSocketFloat, bool], ...]:
    """Returns linked or positive Emission and Principled BSDF strength sockets reaching active Cycles output, each with whether a valid unmuted link feeds it."""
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
                return ((node, inner, path) for inner in node.inputs if inner.enabled and not inner.is_unavailable)

    def emitted(node: bpy.types.Node, /) -> tuple[str, ...]:
        match node:
            case bpy.types.ShaderNodeEmission():
                return ("Strength",)
            case bpy.types.ShaderNodeBsdfPrincipled():
                return ("Emission Strength",)
            case _:
                return ()

    states = reached(
        ((output, socket, ()) for tree in roots for output in option.of_optional(tree.get_output_node("CYCLES")).to_list() for socket in output.inputs if socket.enabled and not socket.is_unavailable),
        expanded,
    )
    found = dict.fromkeys(
        strength
        for node, socket, _ in states
        if socket.is_output and not node.mute
        for identifier in emitted(node)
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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["emitters", "emitting", "strengths"]
