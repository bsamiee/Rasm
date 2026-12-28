"""Read the Blender graph behind an exported material."""

from collections.abc import Callable, Mapping
from pathlib import PurePosixPath
from types import MappingProxyType
from typing import Final, Literal

import bpy
from msgspec import Struct
import PyOpenColorIO

from rasm.image_data.images import image_colorspace
from rasm.materials.interchange.exports.meshes import BoundMeshes
from rasm.materials.interchange.exports.networks import ShaderNetwork
from rasm.nodes.trees.traversal import feeds, nested, SocketOccurrence, upstream
from rasm.records.traversal import reachable

# --- [VALUES] ---------------------------------------------------------------------------

OUTPUT_TARGETS: Final[Mapping[str, Literal["CYCLES", "EEVEE"]]] = MappingProxyType({"CYCLES": "CYCLES", "BLENDER_EEVEE": "EEVEE"})

# --- [TYPES] ----------------------------------------------------------------------------


class SocketSources(Struct, frozen=True):
    """Follow links through reroutes, muted nodes and group instances."""

    follow: Callable[[SocketOccurrence], tuple[SocketOccurrence, ...] | None]

    def providers(self, state: SocketOccurrence, /) -> tuple[SocketOccurrence, ...]:
        """Lists the node outputs and unlinked inputs a socket reads."""

        def linked(held: SocketOccurrence, /) -> tuple[SocketOccurrence, ...]:
            return self.follow(held) or ()

        return tuple(held for held in reachable((state,), linked) if not linked(held))

    def outputs(self, state: SocketOccurrence, /) -> tuple[SocketOccurrence, ...]:
        """Lists the node outputs a socket reads."""
        return tuple(held for held in self.providers(state) if self.follow(held) is None)


class MaterialSource(Struct, frozen=True, kw_only=True):
    """Active Blender terminals, exported image assets and unsupported shader inputs."""

    sockets: SocketSources
    terminals: Mapping[str, SocketOccurrence]
    rebuilt: bool
    assets: Mapping[bpy.types.Image, str]
    spaces: Mapping[PurePosixPath, str]
    displacement_method: str
    unsupported: tuple[str, ...]


class MaterialExport(Struct, frozen=True, kw_only=True):
    """One exported material prim with the graph and the meshes behind it.

    Attributes:
        network: Network of the material prim.
        source: Terminals and images of the Blender material.
        meshes: Meshes bound to the material.
        meters_per_unit: Length of one Blender unit in meters.
    """

    network: ShaderNetwork
    source: MaterialSource
    meshes: BoundMeshes
    meters_per_unit: float


# --- [OPERATIONS] -----------------------------------------------------------------------


def socket_inputs(state: SocketOccurrence, /) -> dict[str, SocketOccurrence]:
    """Reads the enabled inputs of an occurrence's node by socket identifier."""
    return {inlet.socket.identifier: inlet for inlet in state.inputs()}


def material_source(export_texture: Callable[[bpy.types.Image], str], material: bpy.types.Material, engine: str, /) -> MaterialSource | None:
    """Read the engine's active output and export the images its authored network uses."""
    tree = material.node_tree
    if not isinstance(tree, bpy.types.ShaderNodeTree):
        return None
    sockets = SocketSources(upstream(feeds(nested((tree,)))))

    def terminals(node: bpy.types.Node | None, /) -> dict[str, SocketOccurrence]:
        return {
            inlet.identifier: held
            for inlet in (node.inputs if node is not None else ())
            for held in sockets.providers(SocketOccurrence(inlet))
            if sockets.follow(held) is None or (isinstance(held.socket, bpy.types.NodeSocketFloat) and held.socket.default_value)
        }

    def dependencies(state: SocketOccurrence, /) -> tuple[SocketOccurrence, ...]:
        linked = sockets.follow(state)
        return state.inputs() if linked is None else linked

    active, common = (terminals(tree.get_output_node(target)) for target in (OUTPUT_TARGETS.get(engine, "ALL"), "ALL"))
    nodes = tuple(dict.fromkeys(state.node for state in reachable(active.values(), dependencies)))
    rebuilt = any(isinstance(node, bpy.types.ShaderNodeBsdfOpenPBR) or (isinstance(node, bpy.types.ShaderNodeBsdfMetallic) and node.fresnel_type == "PHYSICAL_CONDUCTOR") for node in nodes)
    images = dict.fromkeys(node.image for node in nodes if isinstance(node, bpy.types.ShaderNodeTexImage) and node.image is not None)
    assets = {image: asset for image in images if (asset := export_texture(image))} if rebuilt or active.keys() & {"Displacement", "Thickness"} else {}
    changed = (name for name, state in active.items() if common.get(name) != state)
    omitted = (
        node.bl_idname
        for node in nodes
        if isinstance(node, bpy.types.ShaderNodeTexNoise | bpy.types.ShaderNodeTexVoronoi) or (isinstance(node, bpy.types.ShaderNodeTexImage) and node.projection != "FLAT")
    )
    return MaterialSource(
        sockets=sockets,
        terminals=active,
        rebuilt=rebuilt,
        assets=assets,
        spaces={
            PurePosixPath(asset): PyOpenColorIO.ROLE_DATA if space.isData() else space.getInteropID() or space.getName()
            for image, asset in assets.items()
            for space in image_colorspace(image, PyOpenColorIO.GetCurrentConfig()).to_option().to_list()
        },
        displacement_method=material.displacement_method,
        unsupported=tuple(dict.fromkeys((*changed, *omitted))),
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
