"""Read the Blender graph behind an exported material."""

from collections.abc import Callable, Mapping
from pathlib import PurePosixPath
from types import MappingProxyType
from typing import Final, Literal

import bpy
from expression import Ok
from msgspec import Struct
import PyOpenColorIO

from rasm.image_data.sources.tags import ImageTag
from rasm.materials.exchange.exports.meshes import BoundMeshes
from rasm.materials.exchange.exports.networks import ShaderNetwork
from rasm.nodes.trees.traversal import SocketOccurrence
from rasm.records.trees import reached

# --- [CONSTANTS] ----------------------------------------------------------------------------

OUTPUT_TARGETS: Final[Mapping[str, Literal["CYCLES", "EEVEE"]]] = MappingProxyType({"CYCLES": "CYCLES", "BLENDER_EEVEE": "EEVEE"})


# --- [MODELS] -------------------------------------------------------------------------------


class SocketSources(Struct, frozen=True):
    """Sockets supplying a shader input through links, reroutes, muted nodes and groups.

    Attributes:
        follow: Steps toward the sockets supplying one, empty at an unlinked input and absent at a node output.
    """

    follow: Callable[[SocketOccurrence], tuple[SocketOccurrence, ...] | None]

    def providers(self, state: SocketOccurrence, /) -> tuple[SocketOccurrence, ...]:
        """Lists the node outputs and unlinked inputs a socket reads."""

        def suppliers(inlet: SocketOccurrence, /) -> tuple[SocketOccurrence, ...]:
            return self.follow(inlet) or ()

        return tuple(held for held in reached((state,), suppliers) if not suppliers(held))

    def outputs(self, state: SocketOccurrence, /) -> tuple[SocketOccurrence, ...]:
        """Lists the node outputs a socket reads."""
        return tuple(held for held in self.providers(state) if self.follow(held) is None)


class MaterialSource(Struct, frozen=True, kw_only=True):
    """Terminals and images of one exported material.

    Attributes:
        sockets: Reader of the sockets behind each shader input.
        surface: Closure output of the surface terminal.
        rebuilt: Whether an OpenPBR or physical conductor closure needs its network authored here.
        assets: Exported path of each image the network samples.
        spaces: Color space of each exported path.
        displacement: Displacement output of the displacement terminal.
        displacement_method: Blender displacement method.
        volume: Whether the volume terminal is connected.
        unsupported: Terminals and nodes Blender's USD exporter changes or omits.
    """

    sockets: SocketSources
    surface: SocketOccurrence | None
    rebuilt: bool
    assets: Mapping[bpy.types.Image, str]
    spaces: Mapping[PurePosixPath, str]
    displacement: SocketOccurrence | None
    displacement_method: str
    volume: bool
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


# --- [OPERATIONS] ---------------------------------------------------------------------------


def socket_inputs(state: SocketOccurrence, /) -> dict[str, SocketOccurrence]:
    """Reads the enabled inputs of an occurrence's node by socket identifier."""
    return {inlet.socket.identifier: inlet for inlet in state.inputs()}


def material_source(sockets: SocketSources, export_texture: Callable[[bpy.types.Image], str], material: bpy.types.Material, engine: str, /) -> MaterialSource | None:
    """Reads a material's active output, exporting each image its authored network samples.

    Args:
        sockets: Socket reader shared by the export.
        export_texture: Exports an image beside the stage and returns its path there, empty when refused.
        material: Material Blender is exporting.
        engine: Render engine identifier selecting the active output.

    Returns:
        Source, absent for a material without nodes.
    """
    tree = material.node_tree
    if not isinstance(tree, bpy.types.ShaderNodeTree):
        return None

    def terminals(node: bpy.types.Node | None, /) -> dict[str, SocketOccurrence]:
        return {inlet.identifier: held for inlet in node.inputs for held in sockets.outputs(SocketOccurrence(inlet))} if node is not None else {}

    def dependencies(state: SocketOccurrence, /) -> tuple[SocketOccurrence, ...]:
        linked = sockets.follow(state)
        return state.inputs() if linked is None else linked

    active, common = (terminals(tree.get_output_node(target)) for target in (OUTPUT_TARGETS.get(engine, "ALL"), "ALL"))
    nodes = tuple(dict.fromkeys(state.node for state in reached(active.values(), dependencies)))
    rebuilt = any(isinstance(node, bpy.types.ShaderNodeBsdfOpenPBR) or (isinstance(node, bpy.types.ShaderNodeBsdfMetallic) and node.fresnel_type == "PHYSICAL_CONDUCTOR") for node in nodes)
    images = dict.fromkeys(node.image for node in nodes if isinstance(node, bpy.types.ShaderNodeTexImage) and node.image is not None)
    assets = {image: asset for image in images if (asset := export_texture(image))} if rebuilt or "Displacement" in active else {}
    changed = (name for name, state in active.items() if common.get(name) != state)
    omitted = (
        node.bl_idname
        for node in nodes
        if isinstance(node, bpy.types.ShaderNodeTexNoise | bpy.types.ShaderNodeTexVoronoi) or (isinstance(node, bpy.types.ShaderNodeTexImage) and node.projection != "FLAT")
    )
    return MaterialSource(
        sockets=sockets,
        surface=active.get("Surface"),
        rebuilt=rebuilt,
        assets=assets,
        spaces={
            PurePosixPath(asset): PyOpenColorIO.ROLE_DATA if tag.ok.is_data else tag.ok.interop_id or tag.ok.colorspace for image, asset in assets.items() if isinstance(tag := ImageTag.of(image), Ok)
        },
        displacement=active.get("Displacement"),
        displacement_method=material.displacement_method,
        volume="Volume" in active,
        unsupported=tuple(dict.fromkeys((*changed, *omitted))),
    )


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["MaterialExport", "MaterialSource", "SocketSources", "material_source", "socket_inputs"]
