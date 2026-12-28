"""Emitter discovery through active material output and nested shader trees."""

from collections.abc import Iterable, Mapping
from enum import auto, StrEnum
from functools import cache
from types import MappingProxyType
from typing import Final, Literal

import bpy

from rasm.nodes.trees.traversal import SocketOccurrence, upstream
from rasm.records.traversal import reachable

# --- [VALUES] ---------------------------------------------------------------------------

EMISSION_INPUTS: Final[Mapping[type[bpy.types.Node], tuple[tuple[str, str], ...]]] = MappingProxyType({
    bpy.types.ShaderNodeEmission: (("Strength", "Color"),),
    bpy.types.ShaderNodeBsdfPrincipled: (("Emission Strength", "Emission Color"),),
    bpy.types.ShaderNodeBsdfOpenPBR: (("Emission Luminance", "Emission Color"),),
    bpy.types.ShaderNodeVolumePrincipled: (("Emission Strength", "Emission Color"), ("Blackbody Intensity", "Blackbody Tint")),
})

# --- [TYPES] ----------------------------------------------------------------------------


class Lobe(StrEnum):
    """Ray kind a split child reaches, valued by the `Object` visibility member it holds."""

    VISIBLE_DIFFUSE = auto()
    VISIBLE_GLOSSY = auto()
    VISIBLE_TRANSMISSION = auto()
    VISIBLE_VOLUME_SCATTER = auto()

    @property
    def label(self) -> str:
        """Name of the visibility member, naming split children and their light groups."""
        return bpy.types.Object.bl_rna.properties[self.value].name

    @property
    def slot(self) -> int:
        """Position among lobes, telling apart the split children of one light."""
        return tuple(Lobe).index(self)


# --- [OPERATIONS] -----------------------------------------------------------------------


def strengths(material: bpy.types.Material, /, *, target: Literal["ALL", "EEVEE", "CYCLES"] = "CYCLES") -> tuple[tuple[bpy.types.NodeSocketFloat, bool], ...]:
    """Returns active surface and volume strength sockets, indicating which have an incoming link."""
    tree = material.node_tree
    if not isinstance(tree, bpy.types.ShaderNodeTree) or (output := tree.get_output_node(target)) is None:
        return ()
    followed = upstream()

    def expanded(occurrence: SocketOccurrence, /) -> tuple[SocketOccurrence, ...]:
        edges = followed(occurrence)
        return occurrence.inputs() if edges is None else edges

    @cache
    def emitted(occurrence: SocketOccurrence, /) -> tuple[tuple[bpy.types.NodeSocketFloat, bool], ...]:
        sockets = {inlet.socket.identifier: inlet for inlet in occurrence.inputs()}
        return tuple(
            (strength, linked)
            for name, color in EMISSION_INPUTS.get(type(occurrence.socket.node), ())
            if (level := sockets.get(name)) is not None and isinstance(strength := level.socket, bpy.types.NodeSocketFloat)
            if (linked := bool(followed(level))) or strength.default_value > 0.0
            if (tint := sockets.get(color)) is None or bool(followed(tint)) or not isinstance(tint.socket, bpy.types.NodeSocketColor) or any(tint.socket.default_value[:3])
        )

    roots = (SocketOccurrence(socket) for socket in output.inputs if isinstance(socket, bpy.types.NodeSocketShader) and socket.enabled and not socket.is_unavailable)
    return tuple(dict.fromkeys(pair for occurrence in reachable(roots, expanded) if followed(occurrence) is None for pair in emitted(occurrence)))


def emitting(item: bpy.types.Object) -> bool:
    """Returns whether object is a light or has an emitting material."""
    return isinstance(item.data, bpy.types.Light) or any(strengths(slot.material) for slot in item.material_slots if slot.material is not None)


def emitters(owner: bpy.types.Scene | bpy.types.ViewLayer | bpy.types.Object) -> tuple[bpy.types.Object, ...]:
    """Returns emitting objects of scene, view layer, or one object in owner order."""
    return tuple(filter(emitting, objects_in((owner,))))


def objects_in(owners: Iterable[bpy.types.Scene | bpy.types.ViewLayer | bpy.types.Object], /) -> tuple[bpy.types.Object, ...]:
    """Returns distinct objects in first occurrence order across overlapping owner scopes."""
    return tuple(dict.fromkeys(item for owner in owners for item in ((owner,) if isinstance(owner, bpy.types.Object) else owner.objects)))


def effective_worlds(owner: bpy.types.Scene | bpy.types.ViewLayer, /) -> tuple[bpy.types.World, ...]:
    """Returns distinct worlds used by the scene or view layer."""
    scene, layers = (owner, owner.view_layers) if isinstance(owner, bpy.types.Scene) else (owner.id_data, (owner,))
    return tuple(dict.fromkeys(world for layer in layers if (world := layer.world_override or scene.world) is not None)) if isinstance(scene, bpy.types.Scene) else ()


def light_group(name: str, /) -> str:
    """Returns a name as `ViewLayer.lightgroups` holds it, which replaces dots with underscores."""
    return name.replace(".", "_")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Lobe", "effective_worlds", "emitters", "emitting", "light_group", "objects_in", "strengths"]
