"""Deterministic procedural Blender 5.4 benchmark scene builders (zero checked-in `.blend` binary blobs)."""

import math
from typing import Literal

import bmesh
import bpy
import msgspec
import numpy as np
import numpy.typing as npt

# --- [MODELS] ---------------------------------------------------------------------------


class StudioScene(msgspec.Struct, frozen=True, kw_only=True):
    """Summary metadata of a procedurally generated architectural studio scene."""

    object_count: int
    triangle_count: int
    camera_name: str


# --- [OPERATIONS] -----------------------------------------------------------------------


def _pbr_material(name: str, base_color: tuple[float, float, float, float], *, roughness: float = 0.35, transmission: float = 0.0, metallic: float = 0.0) -> bpy.types.Material:
    material = bpy.data.materials.new(name)
    material.use_nodes = True
    tree = material.node_tree
    assert tree is not None
    tree.nodes.clear()
    output = tree.nodes.new("ShaderNodeOutputMaterial")
    bsdf = tree.nodes.new("ShaderNodeBsdfPrincipled")
    bsdf.inputs["Base Color"].default_value = base_color
    bsdf.inputs["Roughness"].default_value = roughness
    bsdf.inputs["Metallic"].default_value = metallic
    if "Transmission Weight" in bsdf.inputs:
        bsdf.inputs["Transmission Weight"].default_value = transmission
    tree.links.new(bsdf.outputs["BSDF"], output.inputs["Surface"])
    return material


def _subdivided_box_mesh(name: str, size: tuple[float, float, float], *, cuts: int) -> bpy.types.Mesh:
    mesh = bpy.data.meshes.new(name)
    bm = bmesh.new()
    try:
        bmesh.ops.create_cube(bm, size=1.0)
        bmesh.ops.scale(bm, vec=size, verts=bm.verts[:])
        if cuts > 0:
            bmesh.ops.subdivide_edges(bm, edges=bm.edges[:], cuts=cuts, use_grid_fill=True)
        bmesh.ops.triangulate(bm, faces=bm.faces[:])
        bm.to_mesh(mesh)
    finally:
        bm.free()
    mesh.update()
    return mesh


def build_architectural_studio(scene: bpy.types.Scene, /, *, complexity: Literal["easy", "hard"]) -> StudioScene:
    """Generates a deterministic architectural Cornell/pavilion studio with PBR materials, glass fins, and area lights."""
    rib_count = 6 if complexity == "easy" else 36
    cuts = 1 if complexity == "easy" else 6

    plaster = _pbr_material("BenchPlaster", (0.72, 0.70, 0.66, 1.0), roughness=0.75)
    accent = _pbr_material("BenchTerracotta", (0.68, 0.24, 0.14, 1.0), roughness=0.45)
    brass = _pbr_material("BenchBrass", (0.82, 0.64, 0.28, 1.0), roughness=0.22, metallic=0.92)
    glass = _pbr_material("BenchGlass", (0.88, 0.96, 1.0, 1.0), roughness=0.05, transmission=0.90)

    floor_mesh = _subdivided_box_mesh("BenchFloor", (12.0, 12.0, 0.2), cuts=cuts)
    floor_mesh.materials.append(plaster)
    floor = bpy.data.objects.new("BenchFloor", floor_mesh)
    floor.location = (0.0, 0.0, -0.1)
    scene.collection.objects.link(floor)

    wall_mesh = _subdivided_box_mesh("BenchBackWall", (12.0, 0.25, 6.0), cuts=cuts)
    wall_mesh.materials.append(plaster)
    wall = bpy.data.objects.new("BenchBackWall", wall_mesh)
    wall.location = (0.0, 4.5, 3.0)
    scene.collection.objects.link(wall)

    rib_mesh = _subdivided_box_mesh("BenchRib", (0.22, 1.4, 3.8), cuts=cuts)
    rib_mesh.materials.append(accent)
    fin_mesh = _subdivided_box_mesh("BenchGlassFin", (0.08, 1.1, 3.2), cuts=max(1, cuts // 2))
    fin_mesh.materials.append(glass)
    plinth_mesh = _subdivided_box_mesh("BenchPlinth", (1.6, 1.6, 1.2), cuts=cuts)
    plinth_mesh.materials.append(brass)
    plinth = bpy.data.objects.new("BenchPlinth", plinth_mesh)
    plinth.location = (0.0, 0.4, 0.6)
    scene.collection.objects.link(plinth)

    created = [floor, wall, plinth]
    for index in range(rib_count):
        angle = (index / rib_count) * math.pi - math.pi / 2.0
        radius = 3.6
        use_glass = index % 3 == 0
        rib = bpy.data.objects.new(f"BenchRib_{index:03d}", fin_mesh if use_glass else rib_mesh)
        rib.location = (math.sin(angle) * radius, math.cos(angle) * radius * 0.8 + 0.5, 1.9)
        rib.rotation_euler = (0.0, 0.0, -angle)
        scene.collection.objects.link(rib)
        created.append(rib)

    key_data = bpy.data.lights.new("BenchKeyLight", type="AREA")
    assert isinstance(key_data, bpy.types.AreaLight)
    key_data.energy = 650.0
    key_data.size = 3.2
    key = bpy.data.objects.new("BenchKeyLight", key_data)
    key.location = (-3.4, -2.8, 5.2)
    key.rotation_euler = (math.radians(42.0), 0.0, math.radians(-38.0))
    scene.collection.objects.link(key)

    fill_data = bpy.data.lights.new("BenchFillLight", type="AREA")
    assert isinstance(fill_data, bpy.types.AreaLight)
    fill_data.energy = 180.0
    fill_data.size = 4.5
    fill_data.color = (0.85, 0.92, 1.0)
    fill = bpy.data.objects.new("BenchFillLight", fill_data)
    fill.location = (4.2, -1.6, 3.4)
    fill.rotation_euler = (math.radians(58.0), 0.0, math.radians(52.0))
    scene.collection.objects.link(fill)

    camera_data = bpy.data.cameras.new("BenchCamera")
    camera_data.lens = 35.0
    camera = bpy.data.objects.new("BenchCamera", camera_data)
    camera.location = (0.0, -6.2, 2.2)
    camera.rotation_euler = (math.radians(82.0), 0.0, 0.0)
    scene.collection.objects.link(camera)
    scene.camera = camera

    if scene.world is None:
        scene.world = bpy.data.worlds.new("BenchWorld")
    scene.world.use_nodes = True
    world_tree = scene.world.node_tree
    if world_tree is not None:
        bg = next((node for node in world_tree.nodes if node.bl_idname == "ShaderNodeBackground"), None)
        if bg is not None:
            bg.inputs["Color"].default_value = (0.06, 0.07, 0.09, 1.0)
            bg.inputs["Strength"].default_value = 0.8

    triangles = sum(len(obj.data.polygons) for obj in created if isinstance(obj.data, bpy.types.Mesh))
    return StudioScene(object_count=len(created) + 3, triangle_count=triangles, camera_name=camera.name)


def build_instanced_field(scene: bpy.types.Scene, /, *, object_count: int, mesh_cuts: int, idprop_count: int = 0) -> tuple[bpy.types.Object, ...]:
    """Populates `scene` with `object_count` instanced meshes and optional nested IDProperties for depsgraph/undo stress."""
    shared_mesh = _subdivided_box_mesh("BenchInstanceMesh", (0.4, 0.4, 0.4), cuts=mesh_cuts)
    side = max(1, math.isqrt(object_count))
    objects: list[bpy.types.Object] = []
    for index in range(object_count):
        obj = bpy.data.objects.new(f"BenchInst_{index:04d}", shared_mesh)
        obj.location = ((index % side) * 0.75, (index // side) * 0.75, (index % 5) * 0.3)
        obj.rotation_euler = (0.0, 0.0, (index % 12) * 0.25)
        scene.collection.objects.link(obj)
        objects.append(obj)
    if idprop_count > 0 and objects:
        anchor = objects[0]
        anchor["bench_payload"] = {f"k{slot:05d}": slot * 1.25 for slot in range(idprop_count)}
    return tuple(objects)


def build_turntable_scene(scene: bpy.types.Scene, /, *, object_count: int, frame_count: int = 24) -> bpy.types.Object:
    """Builds an animated turntable pivot carrying `object_count` objects for EEVEE offscreen and viewport suites."""
    pivot = bpy.data.objects.new("BenchTurntablePivot", None)
    scene.collection.objects.link(pivot)
    pivot.rotation_euler = (0.0, 0.0, 0.0)
    pivot.keyframe_insert(data_path="rotation_euler", frame=1)
    pivot.rotation_euler = (0.0, 0.0, math.tau)
    pivot.keyframe_insert(data_path="rotation_euler", frame=frame_count)
    scene.frame_start = 1
    scene.frame_end = frame_count

    shared = _subdivided_box_mesh("BenchTurntableCell", (0.35, 0.35, 0.8), cuts=1)
    shared.materials.append(_pbr_material("BenchTurntableMat", (0.45, 0.58, 0.76, 1.0), roughness=0.3))
    for index in range(object_count):
        ring = (index // 16) + 1
        theta = (index % 16) * (math.tau / 16.0)
        obj = bpy.data.objects.new(f"BenchTurn_{index:04d}", shared)
        obj.parent = pivot
        obj.location = (math.cos(theta) * ring * 0.9, math.sin(theta) * ring * 0.9, (index % 3) * 0.35)
        scene.collection.objects.link(obj)

    light_data = bpy.data.lights.new("BenchTurnSun", type="SUN")
    light_data.energy = 3.5
    sun = bpy.data.objects.new("BenchTurnSun", light_data)
    sun.rotation_euler = (math.radians(45.0), 0.0, math.radians(35.0))
    scene.collection.objects.link(sun)

    cam_data = bpy.data.cameras.new("BenchTurnCam")
    cam = bpy.data.objects.new("BenchTurnCam", cam_data)
    cam.location = (0.0, -10.5, 5.5)
    cam.rotation_euler = (math.radians(64.0), 0.0, 0.0)
    scene.collection.objects.link(cam)
    scene.camera = cam
    return pivot


def build_hdr_plate_image(name: str, height: int, width: int, /, *, seed: int = 42) -> tuple[bpy.types.Image, npt.NDArray[np.float32]]:
    """Creates a `float_buffer=True` Blender `Image` filled via `foreach_set` with a deterministic HDR RGBA32F plate."""
    rng = np.random.default_rng(seed)
    y = np.linspace(0.0, 1.0, height, dtype=np.float32)[:, None]
    x = np.linspace(0.0, 1.0, width, dtype=np.float32)[None, :]
    r = (0.08 + 1.8 * x + 0.25 * np.sin(x * 10.0) * np.cos(y * 8.0)).astype(np.float32)
    g = (0.06 + 1.4 * y + 0.15 * np.cos(x * 7.0)).astype(np.float32)
    b = (0.05 + 0.9 * (1.0 - x) + 0.08 * rng.random((height, width), dtype=np.float32)).astype(np.float32)
    a = np.ones((height, width), dtype=np.float32)
    plane = np.ascontiguousarray(np.stack((r, g, b, a), axis=-1), dtype=np.float32)

    image = bpy.data.images.new(name=name, width=width, height=height, alpha=True, float_buffer=True)
    image.pixels.foreach_set(plane.reshape(-1))
    return image, plane


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["StudioScene", "build_architectural_studio", "build_hdr_plate_image", "build_instanced_field", "build_turntable_scene"]
