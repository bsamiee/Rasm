"""Emitter discovery through active material output and nested shader trees."""

from collections.abc import Iterable, Mapping
from functools import cache
from types import MappingProxyType
from typing import Final, Literal

import bpy
from expression import option

from rasm.records.trees import reached

from ...nodes.trees import active_output, feeds

# --- [CONSTANTS] ------------------------------------------------------------------------

EMISSION_INPUTS: Final[Mapping[type[bpy.types.Node], tuple[tuple[str, str], ...]]] = MappingProxyType({
    bpy.types.ShaderNodeEmission: (("Strength", "Color"),),
    bpy.types.ShaderNodeBsdfPrincipled: (("Emission Strength", "Emission Color"),),
    bpy.types.ShaderNodeBsdfOpenPBR: (("Emission Luminance", "Emission Color"),),
    bpy.types.ShaderNodeVolumePrincipled: (("Emission Strength", "Emission Color"), ("Blackbody Intensity", "Blackbody Tint")),
})

# --- [OPERATIONS] -----------------------------------------------------------------------


def strengths(material: bpy.types.Material, /, *, target: Literal["ALL", "EEVEE", "CYCLES"] = "CYCLES") -> tuple[tuple[bpy.types.NodeSocketFloat, bool], ...]:
    """Returns active surface and volume strength sockets, indicating which have an incoming link."""
    tree = material.node_tree
    if not isinstance(tree, bpy.types.ShaderNodeTree) or (output := tree.get_output_node(target)) is None:
        return ()
    group_output = cache(active_output)

    @cache
    def incoming(owner: bpy.types.ID | None, /) -> Mapping[bpy.types.NodeSocket, tuple[tuple[bpy.types.Node, bpy.types.NodeSocket], ...]]:
        return feeds((owner,)) if isinstance(owner, bpy.types.NodeTree) else {}

    def expanded(
        state: tuple[bpy.types.Node, bpy.types.NodeSocket, tuple[bpy.types.ShaderNodeGroup, ...]],
    ) -> Iterable[tuple[bpy.types.Node, bpy.types.NodeSocket, tuple[bpy.types.ShaderNodeGroup, ...]]]:
        node, socket, path = state
        match socket.is_output, node:
            case False, _:
                return ((source, output, path) for source, output in incoming(node.id_data).get(socket, ()))
            case True, _ if node.mute:
                return ((node, output, path) for link in node.internal_links if link.to_socket == socket for output in option.of_optional(link.from_socket).to_list())
            case True, bpy.types.ShaderNodeGroup(node_tree=child) if isinstance(child, bpy.types.ShaderNodeTree):
                return ((output, inner, (*path, node)) for output in group_output(child).to_option().to_list() for inner in output.inputs if inner.identifier == socket.identifier)
            case True, bpy.types.NodeGroupInput() if path:
                return ((path[-1], outer, path[:-1]) for outer in path[-1].inputs if outer.identifier == socket.identifier)
            case _:
                return ((node, inner, path) for inner in node.inputs if inner.enabled and not inner.is_unavailable)

    @cache
    def emitted(node: bpy.types.Node, /) -> tuple[tuple[bpy.types.NodeSocketFloat, bool], ...]:
        names = EMISSION_INPUTS.get(type(node), ())
        if not names:
            return ()
        sockets, fed = {socket.identifier: socket for socket in node.inputs}, incoming(node.id_data)
        return tuple(
            (strength, linked)
            for name, color in names
            if isinstance(strength := sockets.get(name), bpy.types.NodeSocketFloat)
            if (linked := strength in fed) or strength.default_value > 0.0
            if not isinstance(tint := sockets.get(color), bpy.types.NodeSocketColor) or tint in fed or any(tint.default_value[:3])
        )

    states = reached(((output, socket, ()) for socket in output.inputs if isinstance(socket, bpy.types.NodeSocketShader) and socket.enabled and not socket.is_unavailable), expanded)
    return tuple(dict.fromkeys(pair for node, socket, _ in states if socket.is_output and not node.mute for pair in emitted(node)))


def emitting(item: bpy.types.Object) -> bool:
    """Returns whether object is a light or has an emitting material."""
    return isinstance(item.data, bpy.types.Light) or any(strengths(slot.material) for slot in item.material_slots if slot.material is not None)


def emitters(owner: bpy.types.Scene | bpy.types.ViewLayer | bpy.types.Object) -> tuple[bpy.types.Object, ...]:
    """Returns emitting objects of scene, view layer, or one object in owner order."""
    return tuple(filter(emitting, objects_in((owner,))))


def objects_in(owners: Iterable[bpy.types.Scene | bpy.types.ViewLayer | bpy.types.Object], /) -> tuple[bpy.types.Object, ...]:
    """Returns distinct objects in first occurrence order across overlapping owner scopes."""
    return tuple(dict.fromkeys(item for owner in owners for item in ((owner,) if isinstance(owner, bpy.types.Object) else owner.objects)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["emitters", "emitting", "objects_in", "strengths"]
