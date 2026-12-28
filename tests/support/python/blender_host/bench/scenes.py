"""Emissive geometry, compositor outputs, HDR plates and node routing for hosted Blender cases."""

from collections.abc import Buffer, Iterable
import hashlib
from itertools import chain
from pathlib import Path
from typing import Literal

import bpy
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.rna.structs import rna_definition
from rasm.datablocks.rna.writes import written
from rasm.nodes.trees.editing import created, new_group, tree_of
from rasm.nodes.trees.reconciliation import valued
from rasm.testing.arrays import synthetic_hdr_grid
from rasm.testing.outcomes import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _connect(tree: bpy.types.NodeTree, source: bpy.types.Node, outgoing: str | int, target: bpy.types.Node, incoming: str | int) -> None:
    tree.links.new(source.outputs[outgoing], target.inputs[incoming])


def passthrough_sockets(tree: bpy.types.NodeTree, name: str, kind: type[bpy.types.NodeSocket], /) -> None:
    """Declares one interface input and one output of the same name and socket class."""

    def declared(direction: Literal["INPUT", "OUTPUT"], /) -> None:
        settled(written(tree.interface.new_socket(name, in_out=direction), ("socket_type",), rna_definition(kind).identifier))

    seq.iter(declared)(("INPUT", "OUTPUT"))


def emission_plane(scene: bpy.types.Scene, /, *, size: float, name: str) -> tuple[bpy.types.Object, bpy.types.NodeSocketColor]:
    """Links a square emitter and returns its animatable color socket."""
    half = size / 2.0
    mesh = bpy.data.meshes.new(name)
    mesh.from_pydata(((-half, -half, 0.0), (half, -half, 0.0), (half, half, 0.0), (-half, half, 0.0)), (), ((0, 1, 2, 3),))
    material = bpy.data.materials.new(name)
    tree = settled(tree_of(material))
    tree.nodes.clear()
    output = settled(created(tree, bpy.types.ShaderNodeOutputMaterial))
    emitter = settled(created(tree, bpy.types.ShaderNodeEmission))
    _connect(tree, emitter, 0, output, "Surface")
    assert emitter.inputs is not None
    color = emitter.inputs["Color"]
    mesh.materials.append(material)
    plane = bpy.data.objects.new(name, mesh)
    scene.collection.objects.link(plane)
    return plane, color


def build_hdr_plate_image(name: str, height: int, width: int, /, *, seed: int = 42) -> tuple[bpy.types.Image, NDArray[numpy.float32]]:
    """Creates a `float_buffer=True` Blender `Image` filled via `foreach_set` with a deterministic HDR RGBA32F plate."""
    plane = synthetic_hdr_grid(height, width, channels=4, seed=seed)
    image = bpy.data.images.new(name=name, width=width, height=height, alpha=True, float_buffer=True)
    image.pixels.foreach_set(memoryview(plane.reshape(-1)))
    return image, plane


def digest_node_tree(tree: bpy.types.NodeTree, /) -> str:
    """Hashes node routing, group bindings, and ordered connections and interface items."""

    def node_row(node: bpy.types.Node, /) -> tuple[object, ...]:
        shared = node.name, node.bl_idname, node.mute
        match node:
            case bpy.types.NodeGroupOutput():
                return (*shared, node.is_active_output)
            case bpy.types.ShaderNodeOutputLight() | bpy.types.ShaderNodeOutputMaterial() | bpy.types.ShaderNodeOutputWorld():
                return (*shared, node.is_active_output, node.target)
            case (
                bpy.types.CompositorNodeGroup()
                | bpy.types.CompositorNodeCustomGroup()
                | bpy.types.GeometryNodeGroup()
                | bpy.types.GeometryNodeCustomGroup()
                | bpy.types.ShaderNodeGroup()
                | bpy.types.ShaderNodeCustomGroup()
                | bpy.types.TextureNodeGroup()
                | bpy.types.NodeCustomGroup()
            ):
                bound = node.node_tree
                return (*shared, _id_reference(bound) if bound is not None else None)
            case _:
                return shared

    def interface_row(item: bpy.types.NodeTreeInterfaceItem, /) -> tuple[object, ...]:
        match item:
            case bpy.types.NodeTreeInterfaceSocket():
                return item.item_type, item.in_out, item.bl_socket_idname, item.identifier, item.name, item.is_panel_toggle, item.structure_type
            case bpy.types.NodeTreeInterfacePanel():
                return item.item_type, item.identifier, item.name, tuple(map(interface_row, item.interface_items))
            case _:
                raise TypeError(f"Unexpected interface item {item.item_type}")

    def endpoint(node: bpy.types.Node | None, socket: bpy.types.NodeSocket | None, /) -> tuple[tuple[str, ...], tuple[str, ...]]:
        return (() if node is None else (node.name,)), (() if socket is None else (socket.identifier,))

    nodes = sorted(tree.nodes, key=lambda node: node.name)
    items = tree.interface.root_panel.interface_items
    links = sorted(
        (endpoint(link.to_node, target), -link.multi_input_sort_id if target is not None and target.is_multi_input else 0, endpoint(link.from_node, link.from_socket), link.is_muted)
        for link in tree.links
        for target in (link.to_socket,)
    )
    rows = chain(((tree.bl_idname, len(nodes), len(items), len(links)),), map(node_row, nodes), map(interface_row, items), ((target, source, muted) for target, _, source, muted in links))
    return _digest_buffers(map(msgspec.msgpack.encode, rows))


def _digest_buffers(buffers: Iterable[Buffer], /) -> str:
    digest = hashlib.blake2b(digest_size=8)
    seq.iter(digest.update)(buffers)
    return digest.hexdigest()


def _id_reference(block: bpy.types.ID, /) -> tuple[str, tuple[str, ...]]:
    library = block.library
    return block.name, () if library is None else (library.filepath,)


def attach_exr_compositor_sink(scene: bpy.types.Scene, /, *, directory: Path | None = None, file_name: str = "result_####", exposure: float = 0.0) -> bpy.types.CompositorNodeOutputFile:
    """Adds a compositor effect with a scene-linear RGBA EXR output."""
    tree = settled(new_group(bpy.types.CompositorNodeTree, "EXR capture"))
    passthrough_sockets(tree, "Image", bpy.types.NodeSocketColor)
    source = settled(created(tree, bpy.types.NodeGroupInput))
    end = settled(created(tree, bpy.types.NodeGroupOutput))
    sink = settled(created(tree, bpy.types.CompositorNodeOutputFile))
    if directory is not None:
        sink.directory = str(directory)
    sink.file_name = file_name
    fmt = sink.format
    fmt.media_type = "IMAGE"
    fmt.file_format = "OPEN_EXR"
    fmt.color_depth = "32"
    fmt.color_mode = "RGBA"
    sink.file_output_items.clear()
    sink.file_output_items.new("RGBA", "Image")

    def exposed() -> bpy.types.Node:
        node = settled(created(tree, bpy.types.CompositorNodeExposure))
        assert node.inputs is not None
        settled(valued(node.inputs, {"Exposure": exposure}, {}))
        _connect(tree, source, "Image", node, "Image")
        return node

    image = exposed() if exposure else source
    _connect(tree, image, "Image", sink, 0)
    _connect(tree, image, "Image", end, "Image")
    entry = scene.compositor_effects.new(tree.name)
    entry.node_group = tree
    entry.enable_for_render = True
    return sink


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["attach_exr_compositor_sink", "build_hdr_plate_image", "digest_node_tree", "emission_plane", "passthrough_sockets"]
