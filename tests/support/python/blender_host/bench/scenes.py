"""Deterministic procedural Blender 5.4 benchmark scene and HDR plate builders (zero checked-in `.blend` blobs)."""

from contextlib import ExitStack
import math
from pathlib import Path
from typing import Literal

import bmesh
import bpy
from expression.collections import seq
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.blender.data import Snapshot
from rasm.testing import settled
from rasm.testing.arrays import digest_array, synthetic_hdr_grid
from rasm.testing.bench import digest_bytes

# --- [MODELS] ---------------------------------------------------------------------------


class StudioScene(msgspec.Struct, frozen=True, kw_only=True):
    """Summary metadata of a procedurally generated architectural studio scene."""

    object_count: int
    triangle_count: int
    camera_name: str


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
    output = tree.nodes.new("ShaderNodeOutputMaterial")
    bsdf = tree.nodes.new("ShaderNodeBsdfPrincipled")
    _set_socket(bsdf.inputs["Base Color"], base_color)
    _set_socket(bsdf.inputs["Roughness"], roughness)
    _set_socket(bsdf.inputs["Metallic"], metallic)
    _set_socket(bsdf.inputs["Transmission Weight"], transmission)
    tree.links.new(bsdf.outputs["BSDF"], output.inputs["Surface"])
    return material


def _subdivided_box_mesh(name: str, size: tuple[float, float, float], *, cuts: int) -> bpy.types.Mesh:
    mesh = bpy.data.meshes.new(name)
    bm = bmesh.new()
    with ExitStack() as cleanup:
        cleanup.callback(bm.free)
        bmesh.ops.create_cube(bm, size=1.0)
        bmesh.ops.scale(bm, vec=size, verts=bm.verts[:])
        match cuts:
            case count if count > 0:
                bmesh.ops.subdivide_edges(bm, edges=bm.edges[:], cuts=count, use_grid_fill=True)
            case _:
                pass
        bmesh.ops.triangulate(bm, faces=bm.faces[:])
        bm.to_mesh(mesh)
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


def build_architectural_studio(scene: bpy.types.Scene, /, *, complexity: Literal["easy", "hard"]) -> StudioScene:
    """Generates a deterministic architectural studio (~150k tris + volumetric scatter in `hard`) with PBR materials, glass fins, and area lights."""
    rib_count, cuts, fin_cuts, volumetric = (6, 1, 1, False) if complexity == "easy" else (78, 12, 10, True)

    plaster = _pbr_material("BenchPlaster", (0.72, 0.70, 0.66, 1.0), roughness=0.75)
    accent = _pbr_material("BenchTerracotta", (0.68, 0.24, 0.14, 1.0), roughness=0.45)
    brass = _pbr_material("BenchBrass", (0.82, 0.64, 0.28, 1.0), roughness=0.22, metallic=0.92)
    glass = _pbr_material("BenchGlass", (0.88, 0.96, 1.0, 1.0), roughness=0.05, transmission=0.90)

    floor_mesh = _subdivided_box_mesh("BenchFloor", (12.0, 12.0, 0.2), cuts=cuts)
    floor_mesh.materials.append(plaster)
    wall_mesh = _subdivided_box_mesh("BenchBackWall", (12.0, 0.25, 6.0), cuts=cuts)
    wall_mesh.materials.append(plaster)
    rib_mesh = _subdivided_box_mesh("BenchRib", (0.22, 1.4, 3.8), cuts=cuts)
    rib_mesh.materials.append(accent)
    fin_mesh = _subdivided_box_mesh("BenchGlassFin", (0.08, 1.1, 3.2), cuts=fin_cuts)
    fin_mesh.materials.append(glass)
    plinth_mesh = _subdivided_box_mesh("BenchPlinth", (1.6, 1.6, 1.2), cuts=cuts)
    plinth_mesh.materials.append(brass)

    base = (
        _link_object(scene, "BenchFloor", floor_mesh, location=(0.0, 0.0, -0.1)),
        _link_object(scene, "BenchBackWall", wall_mesh, location=(0.0, 4.5, 3.0)),
        _link_object(scene, "BenchPlinth", plinth_mesh, location=(0.0, 0.4, 0.6)),
    )
    ribs = tuple(
        _link_object(scene, f"BenchRib_{index:03d}", fin_mesh if index % 3 == 0 else rib_mesh, location=(math.sin(angle) * 3.6, math.cos(angle) * 2.88 + 0.5, 1.9), rotation=(0.0, 0.0, -angle))
        for index in range(rib_count)
        for angle in ((index / rib_count) * math.pi - math.pi / 2.0,)
    )
    created = (*base, *ribs)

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

    world = scene.world
    match world:
        case None:
            world = scene.world = bpy.data.worlds.new("BenchWorld")
        case _:
            pass
    world_tree = world.node_tree
    assert world_tree is not None
    world_tree.nodes.clear()
    bg = world_tree.nodes.new("ShaderNodeBackground")
    output = world_tree.nodes.new("ShaderNodeOutputWorld")
    _set_socket(bg.inputs["Color"], (0.06, 0.07, 0.09, 1.0))
    _set_socket(bg.inputs["Strength"], 0.8)
    world_tree.links.new(bg.outputs["Background"], output.inputs["Surface"])
    match volumetric:
        case True:
            scatter = world_tree.nodes.new("ShaderNodeVolumeScatter")
            _set_socket(scatter.inputs["Color"], (0.88, 0.92, 0.98, 1.0))
            _set_socket(scatter.inputs["Density"], 0.012)
            _set_socket(scatter.inputs["Anisotropy"], 0.45)
            world_tree.links.new(scatter.outputs["Volume"], output.inputs["Volume"])
        case False:
            pass

    triangles = sum(len(obj.data.polygons) for obj in created if isinstance(obj.data, bpy.types.Mesh))
    return StudioScene(object_count=len(created) + 3, triangle_count=triangles, camera_name=camera.name)


def build_instanced_field(scene: bpy.types.Scene, /, *, object_count: int, mesh_cuts: int, idprop_count: int = 0) -> tuple[bpy.types.Object, ...]:
    """Populates `scene` with `object_count` instanced meshes and optional nested IDProperties for depsgraph/undo stress."""
    shared_mesh = _subdivided_box_mesh("BenchInstanceMesh", (0.4, 0.4, 0.4), cuts=mesh_cuts)
    side = max(1, math.isqrt(object_count))
    objects = tuple(
        _link_object(scene, f"BenchInst_{index:04d}", shared_mesh, location=((index % side) * 0.75, (index // side) * 0.75, (index % 5) * 0.3), rotation=(0.0, 0.0, (index % 12) * 0.25))
        for index in range(object_count)
    )
    match objects:
        case first, *_ if idprop_count > 0:
            first["bench_payload"] = {f"k{slot:05d}": slot * 1.25 for slot in range(idprop_count)}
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

    shared = _subdivided_box_mesh("BenchTurntableCell", (0.35, 0.35, 0.8), cuts=1)
    shared.materials.append(_pbr_material("BenchTurntableMat", (0.45, 0.58, 0.76, 1.0), roughness=0.3))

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


def digest_node_tree(tree: bpy.types.NodeTree, /) -> str:
    """Computes an independent structural digest over a node tree's nodes, interface sockets, and links."""
    node_rows = (f"N:{node.bl_idname}:{node.name}\n" for node in sorted(tree.nodes, key=lambda item: (item.bl_idname, item.name)))

    def interface_row(item: bpy.types.NodeTreeInterfaceItem, /) -> str:
        match item:
            case bpy.types.NodeTreeInterfaceSocket():
                return f"I:{item.position}:{item.in_out}:{item.bl_socket_idname}:{item.identifier}:{item.name}\n"
            case bpy.types.NodeTreeInterfacePanel():
                return f"I:{item.position}:PANEL:{item.identifier}:{item.name}\n"
            case _:
                raise TypeError(f"Unexpected interface item {item.item_type}")

    interface_rows = map(interface_row, tree.interface.items_tree)
    link_tuples = sorted(
        (
            "" if link.from_node is None else link.from_node.name,
            "" if link.from_socket is None else link.from_socket.identifier,
            "" if link.to_node is None else link.to_node.name,
            "" if link.to_socket is None else link.to_socket.identifier,
        )
        for link in tree.links
    )
    link_rows = (f"L:{fn}.{fs}->{tn}.{ts}\n" for fn, fs, tn, ts in link_tuples)
    return digest_bytes("".join((*node_rows, *interface_rows, *link_rows)).encode())


def digest_scene_geometry(scene: bpy.types.Scene, /) -> str:
    """Hashes each mesh's coordinates and polygon topology once, and every object's transform and mesh reference."""

    def _mesh_digest(mesh: bpy.types.Mesh, /) -> tuple[str, str, str]:
        coordinates = numpy.empty(len(mesh.vertices) * 3, dtype=numpy.float32)
        indices = numpy.empty(len(mesh.loops), dtype=numpy.int32)
        loop_totals = numpy.empty(len(mesh.polygons), dtype=numpy.int32)
        mesh.vertices.foreach_get("co", coordinates)
        mesh.loops.foreach_get("vertex_index", indices)
        mesh.polygons.foreach_get("loop_total", loop_totals)
        return digest_array(coordinates), digest_array(indices), digest_array(loop_totals)

    objects = tuple(sorted(scene.objects, key=lambda item: item.name))
    meshes = {mesh: _mesh_digest(mesh) for mesh in frozenset(obj.data for obj in objects if isinstance(obj.data, bpy.types.Mesh))}
    rows = (
        f"{obj.name}:{obj.type}:{meshes[obj.data] if isinstance(obj.data, bpy.types.Mesh) else None}:{tuple(round(float(axis), 6) for row in obj.matrix_basis for axis in row)}\n" for obj in objects
    )
    return digest_bytes("".join(rows).encode())


def attach_exr_compositor_sink(scene: bpy.types.Scene, /, *, directory: Path | None = None, file_name: str = "result_####", exposure: float = 0.0) -> bpy.types.CompositorNodeOutputFile:
    """Adds a compositor effect with a scene-linear RGBA EXR output."""
    tree = bpy.data.node_groups.new("EXR capture", "CompositorNodeTree")
    assert tree is not None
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
    inputs = sink.inputs
    assert inputs is not None
    image = source.outputs["Image"]
    match exposure:
        case 0.0:
            pass
        case _:
            node = tree.nodes.new(bpy.types.CompositorNodeExposure.__name__)
            stops = node.inputs["Exposure"]
            assert isinstance(stops, bpy.types.NodeSocketFloat)
            stops.default_value = exposure
            tree.links.new(image, node.inputs["Image"])
            image = node.outputs["Image"]
    tree.links.new(image, inputs[0])
    tree.links.new(image, end.inputs["Image"])
    entry = scene.compositor_effects.new(tree.name)
    entry.node_group = tree
    entry.enable_for_render = True
    return sink


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "StudioScene",
    "attach_exr_compositor_sink",
    "build_architectural_studio",
    "build_hdr_plate_image",
    "build_instanced_field",
    "build_turntable_scene",
    "digest_node_tree",
    "digest_scene_geometry",
]
