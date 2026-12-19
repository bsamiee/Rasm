"""Emitter discovery through active Cycles output and nested shader trees."""

from collections.abc import Iterable
from typing import Literal

import bpy
from expression import option, try_downcast

from rasm.records.trees import reached

from ...nodes.sockets import socket_at
from ...nodes.trees import active_output, feeds, nested

# --- [OPERATIONS] -----------------------------------------------------------------------


def strengths(material: bpy.types.Material, /, *, target: Literal["ALL", "EEVEE", "CYCLES"] = "CYCLES") -> tuple[tuple[bpy.types.NodeSocketFloat, bool], ...]:
    """Returns active surface and volume strength sockets, indicating which have an incoming link."""
    roots = option.of_optional(try_downcast(bpy.types.ShaderNodeTree, material.node_tree)).to_list()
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

    def emitted(node: bpy.types.Node, /) -> Iterable[bpy.types.NodeSocketFloat]:
        def colored(name: str | None) -> bool:
            tint = option.of_optional(name).bind(lambda key: socket_at(node.inputs, key).to_option())
            return all(not isinstance(socket, bpy.types.NodeSocketColor) or socket in fed or any(socket.default_value[:3]) for socket in tint.to_list())

        names: tuple[tuple[str, str | None], ...]
        match node:
            case bpy.types.ShaderNodeEmission():
                names = (("Strength", "Color"),)
            case bpy.types.ShaderNodeBsdfPrincipled():
                names = (("Emission Strength", "Emission Color"),)
            case bpy.types.ShaderNodeVolumePrincipled():
                names = (("Emission Strength", "Emission Color"), ("Blackbody Intensity", None))
            case _:
                names = ()
        return (
            strength
            for name, color in names
            for strength in socket_at(node.inputs, name).to_option().to_list()
            if isinstance(strength, bpy.types.NodeSocketFloat) and (strength in fed or strength.default_value > 0.0) and colored(color)
        )

    states = reached(
        (
            (output, socket, ())
            for tree in roots
            for output in option.of_optional(tree.get_output_node(target)).to_list()
            for socket in output.inputs
            if socket.identifier in {"Surface", "Volume"} and socket.enabled and not socket.is_unavailable
        ),
        expanded,
    )
    found = dict.fromkeys(strength for node, socket, _ in states if socket.is_output and not node.mute for strength in emitted(node))
    return tuple((strength, strength in fed) for strength in found)


def emitting(item: bpy.types.Object) -> bool:
    """Returns whether object is a light or has an emitting material."""
    return isinstance(item.data, bpy.types.Light) or any(strengths(slot.material) for slot in item.material_slots if slot.material is not None)


def emitters(owner: bpy.types.Scene | bpy.types.ViewLayer | bpy.types.Object) -> tuple[bpy.types.Object, ...]:
    """Returns emitting objects of scene, view layer, or one object in owner order."""
    return tuple(item for item in (owner.objects if isinstance(owner, bpy.types.Scene | bpy.types.ViewLayer) else (owner,)) if emitting(item))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["emitters", "emitting", "strengths"]
