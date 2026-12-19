"""Deterministic procedural Blender 5.4 benchmark scene and HDR plate builders (zero checked-in `.blend` blobs)."""

from collections.abc import Buffer, Iterable, Iterator
from contextlib import ExitStack
import hashlib
from itertools import chain
import math
from pathlib import Path
from typing import Literal

import bmesh
import bpy
from expression.collections import seq
from mathutils import Matrix
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.blender.data.ids.ownership import copied_block
from rasm.blender.data.rna.snapshots import Snapshot
from rasm.blender.nodes.sockets import new_group
from rasm.testing.arrays import synthetic_hdr_grid
from rasm.testing.outcomes import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _set_socket(socket: bpy.types.NodeSocket, value: float | tuple[float, float, float, float], /) -> None:
    match socket, value:
        case bpy.types.NodeSocketColor(), tuple():
            socket.default_value = value
        case bpy.types.NodeSocketFloat() | bpy.types.NodeSocketFloatFactor(), float():
            socket.default_value = value
        case _:
            raise TypeError(f"Unsupported socket assignment {type(socket).__name__} = {value!r}")


def _pbr_material(name: str, base_color: tuple[float, float, float, float], *, roughness: float = 0.35, transmission: float = 0.0, metallic: float = 0.0) -> bpy.types.Material:
    material = bpy.data.materials.new(name)
    tree = material.node_tree
    assert tree is not None
    tree.nodes.clear()
    output = tree.nodes.new(bpy.types.ShaderNodeOutputMaterial.__name__)
    bsdf = tree.nodes.new(bpy.types.ShaderNodeBsdfPrincipled.__name__)
    _set_socket(bsdf.inputs["Base Color"], base_color)
    _set_socket(bsdf.inputs["Roughness"], roughness)
    _set_socket(bsdf.inputs["Metallic"], metallic)
    _set_socket(bsdf.inputs["Transmission Weight"], transmission)
    tree.links.new(bsdf.outputs["BSDF"], output.inputs["Surface"])
    return material


def _subdivided_box_mesh(name: str, size: tuple[float, float, float], *, cuts: int, material: bpy.types.Material | None = None) -> bpy.types.Mesh:
    bm = bmesh.new()
    with ExitStack() as cleanup:
        cleanup.callback(bm.free)
        bmesh.ops.create_cube(bm, size=1.0, matrix=Matrix.Diagonal((*size, 1.0)))
        match cuts:
            case count if count > 0:
                bmesh.ops.subdivide_edges(bm, edges=bm.edges[:], cuts=count, use_grid_fill=True)
            case _:
                pass
        bmesh.ops.triangulate(bm, faces=bm.faces[:])
        mesh = bpy.data.meshes.new(name)
        bm.to_mesh(mesh)
    match material:
        case bpy.types.Material():
            mesh.materials.append(material)
        case None:
            pass
    mesh.update()
    return mesh


def _link_object(
    scene: bpy.types.Scene, name: str, data: bpy.types.ID | None, *, location: tuple[float, float, float] = (0.0, 0.0, 0.0), rotation: tuple[float, float, float] = (0.0, 0.0, 0.0)
) -> bpy.types.Object:
    obj = bpy.data.objects.new(name, data)
    obj.location = location
    obj.rotation_euler = rotation
    scene.collection.objects.link(obj)
    return obj


def emission_plane(scene: bpy.types.Scene, /, *, size: float, name: str) -> tuple[bpy.types.Object, bpy.types.NodeSocketColor]:
    """Links a square emitter and returns its animatable color socket."""
    half = size / 2.0
    mesh = bpy.data.meshes.new(name)
    mesh.from_pydata(((-half, -half, 0.0), (half, -half, 0.0), (half, half, 0.0), (-half, half, 0.0)), (), ((0, 1, 2, 3),))
    material = bpy.data.materials.new(name)
    tree = material.node_tree
    assert tree is not None
    tree.nodes.clear()
    output = tree.nodes.new(bpy.types.ShaderNodeOutputMaterial.__name__)
    emitter = tree.nodes.new(bpy.types.ShaderNodeEmission.__name__)
    tree.links.new(emitter.outputs[0], output.inputs["Surface"])
    color = emitter.inputs["Color"]
    assert isinstance(color, bpy.types.NodeSocketColor)
    mesh.materials.append(material)
    return _link_object(scene, name, mesh), color


def build_architectural_studio(scene: bpy.types.Scene, /, *, complexity: Literal["easy", "hard"]) -> None:
    """Generates a deterministic architectural studio (~150k tris + volumetric scatter in `hard`) with PBR materials, glass fins, and area lights."""
    rib_count, cuts, fin_cuts, volumetric = (6, 1, 1, False) if complexity == "easy" else (78, 12, 10, True)

    plaster = _pbr_material("BenchPlaster", (0.72, 0.70, 0.66, 1.0), roughness=0.75)
    accent = _pbr_material("BenchTerracotta", (0.68, 0.24, 0.14, 1.0), roughness=0.45)
    brass = _pbr_material("BenchBrass", (0.82, 0.64, 0.28, 1.0), roughness=0.22, metallic=0.92)
    glass = _pbr_material("BenchGlass", (0.88, 0.96, 1.0, 1.0), roughness=0.05, transmission=0.90)

    floor_mesh = _subdivided_box_mesh("BenchFloor", (12.0, 12.0, 0.2), cuts=cuts, material=plaster)
    wall_mesh = _subdivided_box_mesh("BenchBackWall", (12.0, 0.25, 6.0), cuts=cuts, material=plaster)
    rib_mesh = _subdivided_box_mesh("BenchRib", (0.22, 1.4, 3.8), cuts=cuts, material=accent)
    fin_mesh = _subdivided_box_mesh("BenchGlassFin", (0.08, 1.1, 3.2), cuts=fin_cuts, material=glass)
    plinth_mesh = _subdivided_box_mesh("BenchPlinth", (1.6, 1.6, 1.2), cuts=cuts, material=brass)

    _link_object(scene, "BenchFloor", floor_mesh, location=(0.0, 0.0, -0.1))
    _link_object(scene, "BenchBackWall", wall_mesh, location=(0.0, 4.5, 3.0))
    _link_object(scene, "BenchPlinth", plinth_mesh, location=(0.0, 0.4, 0.6))

    def rib(index: int, /) -> None:
        angle = index * math.pi / rib_count - math.pi / 2.0
        _link_object(scene, f"BenchRib_{index:03d}", fin_mesh if index % 3 == 0 else rib_mesh, location=(math.sin(angle) * 3.6, math.cos(angle) * 2.88 + 0.5, 1.9), rotation=(0.0, 0.0, -angle))

    seq.iter(rib)(range(rib_count))
    key_data = bpy.data.lights.new("BenchKeyLight", type="AREA")
    assert isinstance(key_data, bpy.types.AreaLight)
    key_data.energy, key_data.size = 650.0, 3.2
    _link_object(scene, "BenchKeyLight", key_data, location=(-3.4, -2.8, 5.2), rotation=(math.radians(42.0), 0.0, math.radians(-38.0)))

    fill_data = bpy.data.lights.new("BenchFillLight", type="AREA")
    assert isinstance(fill_data, bpy.types.AreaLight)
    fill_data.energy, fill_data.size, fill_data.color = 180.0, 4.5, (0.85, 0.92, 1.0)
    _link_object(scene, "BenchFillLight", fill_data, location=(4.2, -1.6, 3.4), rotation=(math.radians(58.0), 0.0, math.radians(52.0)))

    camera_data = bpy.data.cameras.new("BenchCamera")
    camera_data.lens = 35.0
    camera = _link_object(scene, "BenchCamera", camera_data, location=(0.0, -6.2, 2.2), rotation=(math.radians(82.0), 0.0, 0.0))
    scene.camera = camera

    match scene.world:
        case None:
            world = scene.world = bpy.data.worlds.new("BenchWorld")
        case bpy.types.World(users=users, library=None) as world if users <= 1:
            pass
        case bpy.types.World() as existing:
            world = scene.world = settled(copied_block(existing))
    world_tree = world.node_tree
    assert world_tree is not None
    world_tree.nodes.clear()
    bg = world_tree.nodes.new(bpy.types.ShaderNodeBackground.__name__)
    output = world_tree.nodes.new(bpy.types.ShaderNodeOutputWorld.__name__)
    _set_socket(bg.inputs["Color"], (0.06, 0.07, 0.09, 1.0))
    _set_socket(bg.inputs["Strength"], 0.8)
    world_tree.links.new(bg.outputs["Background"], output.inputs["Surface"])
    match volumetric:
        case True:
            scatter = world_tree.nodes.new(bpy.types.ShaderNodeVolumeScatter.__name__)
            _set_socket(scatter.inputs["Color"], (0.88, 0.92, 0.98, 1.0))
            _set_socket(scatter.inputs["Density"], 0.012)
            _set_socket(scatter.inputs["Anisotropy"], 0.45)
            world_tree.links.new(scatter.outputs["Volume"], output.inputs["Volume"])
        case False:
            pass


def build_instanced_field(scene: bpy.types.Scene, /, *, object_count: int, mesh_cuts: int, idprop_count: int = 0) -> tuple[bpy.types.Object, ...]:
    """Populates `scene` with `object_count` instanced meshes and optional nested IDProperties for depsgraph/undo stress."""
    match object_count:
        case 0:
            return ()
        case count:
            side = math.isqrt(count)
            shared_mesh = _subdivided_box_mesh("BenchInstanceMesh", (0.4, 0.4, 0.4), cuts=mesh_cuts)
            objects = tuple(
                _link_object(scene, f"BenchInst_{index:04d}", shared_mesh, location=((index % side) * 0.75, (index // side) * 0.75, (index % 5) * 0.3), rotation=(0.0, 0.0, (index % 12) * 0.25))
                for index in range(count)
            )
            match idprop_count:
                case slots if slots > 0:
                    objects[0]["bench_payload"] = {f"k{slot:05d}": slot * 1.25 for slot in range(slots)}
                case _:
                    pass
            return objects


def build_turntable_scene(scene: bpy.types.Scene, /, *, object_count: int, frame_count: int = 24) -> bpy.types.Object:
    """Builds an animated turntable pivot carrying `object_count` objects for EEVEE offscreen and viewport suites."""
    pivot = _link_object(scene, "BenchTurntablePivot", None)
    pivot.rotation_euler = (0.0, 0.0, 0.0)
    pivot.keyframe_insert(data_path="rotation_euler", frame=1)
    pivot.rotation_euler = (0.0, 0.0, math.tau)
    pivot.keyframe_insert(data_path="rotation_euler", frame=frame_count)
    scene.frame_start = 1
    scene.frame_end = frame_count

    material = _pbr_material("BenchTurntableMat", (0.45, 0.58, 0.76, 1.0), roughness=0.3)
    shared = _subdivided_box_mesh("BenchTurntableCell", (0.35, 0.35, 0.8), cuts=1, material=material)

    def link_cell(index: int, /) -> None:
        ring = (index // 16) + 1
        theta = (index % 16) * (math.tau / 16.0)
        obj = _link_object(scene, f"BenchTurn_{index:04d}", shared, location=(math.cos(theta) * ring * 0.9, math.sin(theta) * ring * 0.9, (index % 3) * 0.35))
        obj.parent = pivot

    seq.iter(link_cell)(range(object_count))

    light_data = bpy.data.lights.new("BenchTurnSun", type="SUN")
    assert isinstance(light_data, bpy.types.SunLight)
    light_data.energy = 3.5
    _link_object(scene, "BenchTurnSun", light_data, rotation=(math.radians(45.0), 0.0, math.radians(35.0)))

    cam_data = bpy.data.cameras.new("BenchTurnCam")
    scene.camera = _link_object(scene, "BenchTurnCam", cam_data, location=(0.0, -10.5, 5.5), rotation=(math.radians(64.0), 0.0, 0.0))
    return pivot


def build_hdr_plate_image(name: str, height: int, width: int, /, *, seed: int = 42) -> tuple[bpy.types.Image, NDArray[numpy.float32]]:
    """Creates a `float_buffer=True` Blender `Image` filled via `foreach_set` with a deterministic HDR RGBA32F plate."""
    plane = synthetic_hdr_grid(height, width, channels=4, seed=seed)
    image = bpy.data.images.new(name=name, width=width, height=height, alpha=True, float_buffer=True)
    image.pixels.foreach_set(plane.reshape(-1))
    return image, plane


def _digest_buffers(buffers: Iterable[Buffer], /) -> str:
    digest = hashlib.blake2b(digest_size=8)
    seq.iter(digest.update)(buffers)
    return digest.hexdigest()


def _id_reference(block: bpy.types.ID, /) -> tuple[str, tuple[str, ...]]:
    library = block.library
    return block.name, () if library is None else (library.filepath,)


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


def _matrix_rows(matrix: Matrix, /) -> tuple[tuple[float, ...], ...]:
    return tuple(row[:] for row in matrix[:])


def digest_scene_geometry(scene: bpy.types.Scene, /) -> str:
    """Hashes stored mesh topology and bindings, object placement, and global visibility at the current pose."""
    objects = sorted(((_id_reference(obj), obj) for obj in scene.objects), key=lambda entry: entry[0])
    unique_meshes = dict.fromkeys(data for _, obj in objects if isinstance(data := obj.data, bpy.types.Mesh))
    meshes = {mesh: _id_reference(mesh) for mesh in unique_meshes}

    def mesh_column[T](elements: "bpy.types.bpy_prop_collection[T]", member: str, length: int, dtype: type[numpy.float32] | type[numpy.int32], /) -> memoryview:
        values = numpy.empty(length, dtype=dtype)
        elements.foreach_get(member, values)
        return memoryview(values.astype(values.dtype.newbyteorder("<"), copy=False))

    def mesh_buffers(mesh: bpy.types.Mesh, /) -> Iterator[Buffer]:
        vertices, edges, corners, faces = mesh.vertices, mesh.edges, mesh.loops, mesh.polygons
        vertex_count, edge_count, corner_count, face_count = map(len, (vertices, edges, corners, faces))
        yield msgspec.msgpack.encode((meshes[mesh], vertex_count, edge_count, corner_count, face_count))
        yield mesh_column(vertices, "co", vertex_count * 3, numpy.float32)
        yield mesh_column(edges, "vertices", edge_count * 2, numpy.int32)
        yield mesh_column(corners, "vertex_index", corner_count, numpy.int32)
        yield mesh_column(corners, "edge_index", corner_count, numpy.int32)
        yield mesh_column(faces, "loop_start", face_count, numpy.int32)

    def parenting(obj: bpy.types.Object, /) -> tuple[object, ...] | None:
        match obj.parent:
            case None:
                return None
            case parent:
                mode = obj.parent_type
                anchor: tuple[float | str, ...]
                match mode:
                    case "BONE":
                        anchor = (obj.parent_bone, obj.parent_bone_head_tail_factor)
                    case "VERTEX":
                        anchor = (obj.parent_vertices[0],)
                    case "VERTEX_3":
                        anchor = tuple(obj.parent_vertices)
                    case _:
                        anchor = ()
                return _id_reference(parent), mode, anchor, _matrix_rows(obj.matrix_parent_inverse)

    def object_row(entry: tuple[tuple[str, tuple[str, ...]], bpy.types.Object], /) -> tuple[object, ...]:
        reference, obj = entry
        mesh = obj.data
        return reference, obj.type, meshes[mesh] if isinstance(mesh, bpy.types.Mesh) else None, _matrix_rows(obj.matrix_basis), parenting(obj), obj.hide_viewport, obj.hide_render

    header = msgspec.msgpack.encode((len(meshes), len(objects)))
    mesh_rows = chain.from_iterable(map(mesh_buffers, sorted(meshes, key=lambda mesh: meshes[mesh])))
    return _digest_buffers(chain((header,), mesh_rows, map(msgspec.msgpack.encode, map(object_row, objects))))


def attach_exr_compositor_sink(scene: bpy.types.Scene, /, *, directory: Path | None = None, file_name: str = "result_####", exposure: float = 0.0) -> bpy.types.CompositorNodeOutputFile:
    """Adds a compositor effect with a scene-linear RGBA EXR output."""
    tree = settled(new_group(bpy.types.CompositorNodeTree, "EXR capture"))
    sockets = (tree.interface.new_socket(name="Image", in_out=direction) for direction in ("INPUT", "OUTPUT"))

    def color(socket: bpy.types.NodeTreeInterfaceSocket, /) -> None:
        settled(Snapshot.of(type(socket), {("socket_type",): bpy.types.NodeSocketColor.__name__}).apply(socket).outcome)

    seq.iter(color)(sockets)
    source = tree.nodes.new(bpy.types.NodeGroupInput.__name__)
    end = tree.nodes.new(bpy.types.NodeGroupOutput.__name__)
    sink = tree.nodes.new(bpy.types.CompositorNodeOutputFile.__name__)
    assert isinstance(sink, bpy.types.CompositorNodeOutputFile)
    match directory:
        case None:
            pass
        case path:
            sink.directory = str(path)
    sink.file_name = file_name
    fmt = sink.format
    fmt.media_type = "IMAGE"
    fmt.file_format = "OPEN_EXR"
    fmt.color_depth = "32"
    fmt.color_mode = "RGBA"
    sink.file_output_items.clear()
    sink.file_output_items.new("RGBA", "Image")
    source_image = source.outputs["Image"]
    match exposure:
        case 0.0:
            image = source_image
        case _:
            node = tree.nodes.new(bpy.types.CompositorNodeExposure.__name__)
            stops = node.inputs["Exposure"]
            assert isinstance(stops, bpy.types.NodeSocketFloat)
            stops.default_value = exposure
            tree.links.new(source_image, node.inputs["Image"])
            image = node.outputs["Image"]
    sink_inputs = sink.inputs
    assert sink_inputs is not None
    tree.links.new(image, sink_inputs[0])
    tree.links.new(image, end.inputs["Image"])
    entry = scene.compositor_effects.new(tree.name)
    entry.node_group = tree
    entry.enable_for_render = True
    return sink


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "attach_exr_compositor_sink",
    "build_architectural_studio",
    "build_hdr_plate_image",
    "build_instanced_field",
    "build_turntable_scene",
    "digest_node_tree",
    "digest_scene_geometry",
    "emission_plane",
]
