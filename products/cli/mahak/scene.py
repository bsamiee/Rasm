"""Draws one patch inside Blender: a surface formed by the shader build beside the job, or the maps beside it, lit by the rigs and seen by the cameras of its views."""

from concurrent.futures import ThreadPoolExecutor
import ctypes
import math
from pathlib import Path
from typing import Final

import bpy
from expression import Ok
from mathutils import Vector
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.mahak.grading import Channel, Form, Rig
from rasm.mahak.patches import Facts, Job, Patch, Relief, Render
from rasm.materials.surfaces.fields import SurfaceFields
from rasm.materials.surfaces.outputs import install_surface
from rasm.materials.texture_maps.channels import MapKind
from rasm.materials.texture_maps.sets import DisplacementMap, Textured
from rasm.nodes.expressions.terms import Term
from rasm.nodes.trees.editing import emptied
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, srgb_oetf, xyz_to_oklab
from rasm.records.faults import Outcome
from rasm.textures.materials.listing import Listing, Plane
from rasm.textures.materials.maps import MaterialMaps

# --- [VALUES] ---------------------------------------------------------------------------

VERTICES: Final = 1024
DISTANCES: Final = (0.25e-3, 1e-3, 4e-3)

# --- [TYPES] ----------------------------------------------------------------------------


class Plate(msgspec.Struct, frozen=True):
    """The shaders of one design built for the processor, with the listing of what a texel holds."""

    library: ctypes.CDLL
    listing: Listing

    def formed(self, points: NDArray[numpy.float32], width: float, /) -> Plane:
        """Evaluates the texel of `width` meters around each of `(count, 2)` points in meters, one row of lanes a point."""
        texels = numpy.empty((len(points), ctypes.c_uint.in_dll(self.library, "texel_size").value // 4), numpy.float32)

        def ranged(start: int, /) -> None:
            part, into = points[start : start + VERTICES], texels[start : start + VERTICES]
            self.library.texels_formed(part.ctypes.data_as(ctypes.c_void_p), len(part), ctypes.c_float(width), into.ctypes.data_as(ctypes.c_void_p))

        with ThreadPoolExecutor() as pool:
            tuple(pool.map(ranged, range(0, len(points), VERTICES)))
        return texels

    def baked(self, patch: Patch, /) -> MaterialMaps:
        """Evaluates a patch, the top row first."""
        width = patch.across / patch.texels
        steps = (numpy.arange(patch.texels) + 0.5) * width
        points = numpy.stack(numpy.meshgrid(patch.origin[0] + steps, patch.origin[1] + steps), -1).reshape(-1, 2).astype(numpy.float32)
        lanes = self.formed(numpy.ascontiguousarray(points), width).reshape(patch.texels, patch.texels, -1)
        return MaterialMaps.of(self.listing, ((name, lanes[..., channel.property : channel.property + channel.lanes]) for name, channel in self.listing.stored.items()))

    def moved(self, patch: Patch, /) -> dict[str, float]:
        """Measures what a closing camera changes: the mean color between texels of `DISTANCES`, in shares of it, and the lightness of a texel over 16 shifts of a sixteenth of its width."""
        points = numpy.random.default_rng(1).random((64 * 64, 2), numpy.float32) * 4.0 + patch.origin
        means = numpy.array([seen(self.formed(numpy.ascontiguousarray(points, numpy.float32), width)).mean(0) for width in DISTANCES])
        width = patch.across / patch.texels
        shifted = [xyz_to_oklab(seen(self.formed(numpy.ascontiguousarray(points + (shift * width / 16.0, 0.0), numpy.float32), width)) @ BT709_RGB_TO_XYZ.T)[..., 0] for shift in range(16)]
        return {"drift": float(numpy.ptp(means, 0).max() / max(float(means.mean()), 1e-4)), "flicker": float(numpy.std(shifted, 0).mean())}


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SURFACES]


def seen(lanes: Plane, /) -> Plane:
    """Color a texel shows: its body by its weight, or its conductor where it is metal."""
    metal = lanes[..., 7:8]
    return numpy.asarray((1.0 - metal) * lanes[..., :3] * lanes[..., 3:4] + metal * lanes[..., 4:7], numpy.float32)


def colored(maps: MaterialMaps, /) -> Plane:
    """Color each texel of a bake shows, one texel where it is the same everywhere."""
    return seen(numpy.concatenate(numpy.broadcast_arrays(maps["base_color"], maps["conductor"]), -1))


def faults(maps: MaterialMaps, /) -> tuple[str, ...]:
    """Names what makes a bake void: values that are not finite or leave the limits of their listing, a black surface, or one flat color without relief."""
    listed = maps.listing.channels

    def refused(name: str, plane: Plane, /) -> str | None:
        least, most = (math.copysign(math.inf, sign) if bound is None else bound for bound, sign in ((listed[name].least, -1.0), (listed[name].most, 1.0)))
        low, high = float(plane.min()), float(plane.max())
        return None if least - 1e-5 <= low <= high <= most + 1e-5 else f"{name} runs from {low:.4g} to {high:.4g}, outside {least:g} to {most:g}"

    color = colored(maps)
    clear = any(float(maps[name][..., 3].max()) > 0.0 for name in ("transmission_color", "subsurface_color"))
    return tuple(
        filter(
            None,
            (
                *(refused(name, plane) for name, plane in maps.values.items()),
                f"black, with a mean reflectance of {color.mean():.4f}" if color.mean() < 0.004 and not clear else None,
                "flat, one color without relief" if not {"base_color", "conductor", "height", "coat_height"} & maps.varying.keys() else None,
            ),
        )
    )


def installed(surface: Term, displacement: Term | None, /) -> Outcome[bpy.types.Material]:
    """Makes a material of a shader and the relief that moves the mesh and shades what the mesh cannot hold."""
    return emptied(bpy.data.materials.new(__name__)).bind(lambda held: install_surface(held, surface, __name__, displacement=displacement, method="BOTH"))


def formed(plate: Plate, patch: Patch, /) -> tuple[Outcome[bpy.types.Material], dict[Channel, Plane], Facts]:
    """Bakes a patch into a material, with its color, roughness and height in meters and what makes it void."""
    maps = plate.baked(patch)
    terms = SurfaceFields.from_maps(maps, uv_map="UVMap", name="plate").outputs(1.0)
    shown = {Channel.COLOR: colored(maps), Channel.ROUGHNESS: maps["specular_roughness"], Channel.HEIGHT: maps["coat_height"]}
    planes = {channel: numpy.broadcast_to(plane, (patch.texels, patch.texels, plane.shape[-1])).squeeze() for channel, plane in shown.items()}
    return installed(terms["surface"], terms["displacement"]), planes, Facts(faults=faults(maps), motion=plate.moved(patch))


def photographed(folder: Path, relief: Relief, /) -> tuple[Outcome[bpy.types.Material], dict[Channel, Plane], Facts]:
    """Builds the material of the maps in a folder, with the planes those maps hold."""

    def loaded(kind: MapKind, textured: Textured, /) -> Plane | None:
        if kind not in textured.maps:
            return None
        image = bpy.data.images.load(textured.maps[kind], check_existing=True)
        values = numpy.empty(image.size[0] * image.size[1] * image.channels, numpy.float32)
        image.pixels.foreach_get(values)
        return values.reshape(image.size[1], image.size[0], image.channels)[::-1]

    def built(held: tuple[Textured, tuple[Path, ...]], /) -> tuple[Outcome[bpy.types.Material], dict[Channel, Plane], Facts]:
        textured = msgspec.structs.replace(held[0], displacement=DisplacementMap(scale=relief.meters, midlevel=relief.datum) if relief.meters > 0.0 else None)
        color, rough, gloss, height = (loaded(kind, textured) for kind in (MapKind.BASE_COLOR, MapKind.ROUGHNESS, MapKind.GLOSS, MapKind.DISPLACEMENT))
        planes = {
            Channel.COLOR: None if color is None else numpy.where(color[..., :3] <= 0.04045, color[..., :3] / 12.92, ((color[..., :3] + 0.055) / 1.055) ** 2.4),
            Channel.ROUGHNESS: rough[..., 0] if rough is not None else 1.0 - gloss[..., 0] if gloss is not None else None,
            Channel.HEIGHT: None if height is None else relief.meters * height[..., 0],
        }
        return installed(*textured.shader()), {channel: plane for channel, plane in planes.items() if plane is not None}, Facts()

    return Textured.from_paths(sorted(folder.iterdir())).map(built).default_with(lambda faults: (Ok(bpy.data.materials.new("none")), {}, Facts(faults=tuple(fault.message for fault in faults))))


# --- [SCENE]


def panel(patch: Patch, /) -> bpy.types.Object:
    """Adds the patch as a grid in the plane, facing up with its top row away from the camera."""
    bpy.ops.mesh.primitive_grid_add(x_subdivisions=VERTICES, y_subdivisions=VERTICES, size=patch.across, calc_uvs=True)
    held = bpy.context.object
    held.data.shade_smooth()
    return held


def solid(patch: Patch, /) -> bpy.types.Object:
    """Adds the patch as a slab half as wide with a closed bottom, the surface running over its rounded rim and down sides a break left uneven."""
    held = panel(patch)
    points = numpy.empty((len(held.data.vertices), 3), numpy.float32)
    held.data.vertices.foreach_get("co", points.ravel())
    plane, half, radius = points[:, :2], 0.25 * patch.across, 0.02 * patch.across
    waves, turns = numpy.arange(1, 25), numpy.random.default_rng(1).uniform(0.0, math.tau, (2, 2, 24))

    def broken(axis: int, /) -> NDArray[numpy.float64]:
        along, side = plane[:, 1 - axis] / half, (plane[:, axis] > 0.0).astype(int)
        return half * (1.0 - 0.03 * numpy.abs(numpy.sin(numpy.multiply.outer(along, waves) + turns[axis, side]) / waves**0.8).sum(-1) / 2.0)

    edge = numpy.stack([broken(0), broken(1)], -1)
    past = numpy.maximum(numpy.abs(plane) - (edge - radius), 0.0)
    bend = numpy.minimum(past / radius, math.pi / 2.0)
    down = radius * (1.0 - numpy.cos(bend)) + numpy.maximum(past - radius * math.pi / 2.0, 0.0)
    points[:, :2] = numpy.sign(plane) * (numpy.minimum(numpy.abs(plane), edge - radius) + radius * numpy.sin(bend))
    points[:, 2] = -numpy.minimum(down.max(-1), 0.2 * patch.across)
    held.data.vertices.foreach_set("co", points.ravel())
    held.data.update()
    with bpy.context.temp_override(active_object=held, object=held, selected_editable_objects=[held]):
        bpy.ops.object.mode_set(mode="EDIT")
        bpy.ops.mesh.select_all(action="SELECT")
        bpy.ops.mesh.remove_doubles(threshold=1e-4 * patch.across)
        bpy.ops.mesh.select_all(action="DESELECT")
        bpy.ops.mesh.select_non_manifold()
        bpy.ops.mesh.edge_face_add()
        bpy.ops.object.mode_set(mode="OBJECT")
    return held


def toward(elevation: float, azimuth: float, /) -> Vector:
    """Direction from the middle of the patch toward a point at an elevation above its plane and a turn around it."""
    return Vector((math.cos(elevation) * math.cos(azimuth), math.cos(elevation) * math.sin(azimuth), math.sin(elevation)))


def lit(scene: bpy.types.Scene, rig: Rig, render: Render, /) -> None:
    """Replaces the lamps and the sky of the scene by one rig, scaled so every rig puts the same light on a card facing up.

    Lamps are suns of the angle each spans, which light the whole patch alike and turn with a film.
    The first stands where the plane mirrors it into the camera in a view that asks for it.
    """
    bpy.data.batch_remove([held for held in scene.collection.all_objects if held.type == "LIGHT" or held.name.startswith("flag")])
    world = scene.world or bpy.data.worlds.new("sky")
    scene.world, tree = world, world.node_tree
    tree.nodes.clear()
    tint, sky, output = (tree.nodes.new(kind) for kind in ("ShaderNodeBlackbody", "ShaderNodeBackground", "ShaderNodeOutputWorld"))
    tint.inputs[0].default_value, sky.inputs[1].default_value = rig.kelvin, rig.sky
    tree.links.new(tint.outputs[0], sky.inputs[0])
    tree.links.new(sky.outputs[0], output.inputs[0])
    shot, turn = render.shot, render.shot.turn * (render.frame.time or 0.0) / (render.shot.seconds or 1.0)
    for at, lamp in enumerate(rig.lamps):
        elevation, azimuth = (shot.elevation, math.pi / 2.0) if at == 0 and shot.mirrored else (lamp.elevation, lamp.azimuth + turn)
        sun = bpy.data.lights.new("lamp", "SUN")
        sun.energy, sun.angle, sun.use_temperature, sun.temperature = lamp.share * math.pi / max(math.sin(elevation), 0.05), lamp.width, True, lamp.kelvin
        held = bpy.data.objects.new("lamp", sun)
        held.rotation_euler = toward(elevation, azimuth).to_track_quat("Z", "Y").to_euler()
        scene.collection.objects.link(held)
    if rig.flag is not None:
        facing, away = toward(rig.flag.elevation, rig.flag.azimuth), 2.0 * render.across
        bpy.ops.mesh.primitive_plane_add(size=2.0 * away * math.tan(rig.flag.width / 2.0), location=away * facing, rotation=facing.to_track_quat("Z", "Y").to_euler())
        card, black = bpy.context.object, bpy.data.materials.new("black")
        card.name = "flag"
        emptied(black)
        card.data.materials.append(black)


def shot(scene: bpy.types.Scene, render: Render, path: Path, /) -> None:
    """Traces one frame from a camera straight above the patch or `elevation` above its plane."""
    camera = scene.camera or bpy.data.objects.new("camera", bpy.data.cameras.new("camera"))
    if scene.camera is None:
        scene.collection.objects.link(camera)
        scene.camera = camera
    elevation, away = render.shot.elevation, 3.0 * render.across
    camera.location = away * toward(elevation, -math.pi / 2.0)
    camera.rotation_euler = camera.location.to_track_quat("Z", "Y").to_euler()
    camera.data.type = "ORTHO" if elevation >= math.pi / 2.0 else "PERSP"
    camera.data.ortho_scale, camera.data.angle = render.across, 2.0 * math.atan(0.5 * render.across / away)
    camera.data.clip_start, camera.data.clip_end = 0.01 * render.across, 100.0 * render.across
    frame, (left, low, side) = scene.render, render.window
    frame.resolution_x = frame.resolution_y = render.pixels
    frame.use_border = frame.use_crop_to_border = side < 1.0
    frame.border_min_x, frame.border_max_x, frame.border_min_y, frame.border_max_y = left, left + side, low, low + side
    scene.cycles.samples, frame.filepath = render.samples, str(path)
    bpy.ops.render.render(write_still=True)


def mapped(channel: Channel, plane: Plane, path: Path, /) -> None:
    """Writes one plane as a picture: color through the sRGB curve, roughness as it is and height from its lowest to its highest."""
    low, high = numpy.percentile(plane, (0.5, 99.5)) if channel is Channel.HEIGHT else (0.0, 1.0)
    shown = numpy.clip((plane - low) / max(float(high - low), 1e-12), 0.0, 1.0)
    rgb = srgb_oetf(shown) if channel is Channel.COLOR else numpy.repeat(shown[..., None], 3, -1)
    image = bpy.data.images.new(channel, plane.shape[1], plane.shape[0], is_data=True)
    image.pixels.foreach_set(numpy.dstack((rgb, numpy.ones(plane.shape[:2])))[::-1].astype(numpy.float32).ravel())
    image.file_format = "PNG"
    image.save(filepath=str(path))


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


def drawn(folder: str, /) -> None:
    """Draws the patch of the job in a folder, and writes its planes and what it found beside the pictures."""
    here, out = Path(folder), Path(folder, "out")
    out.mkdir()
    job = msgspec.json.decode(here.joinpath("job.json").read_bytes(), type=Job)
    bpy.ops.wm.read_factory_settings(use_empty=True)
    scene = bpy.context.scene
    scene.render.engine, scene.cycles.device, scene.cycles.use_denoising, scene.render.use_persistent_data = "CYCLES", "CPU", False, True
    scene.display_settings.display_device, scene.view_settings.view_transform = "sRGB", "Standard"
    scene.render.image_settings.file_format, scene.render.image_settings.color_mode = "PNG", "RGB"
    material, planes, facts = (
        photographed(here / "maps", job.relief)
        if job.relief is not None
        else formed(Plate(ctypes.CDLL(str(here / "plate.so")), msgspec.json.decode(here.joinpath("channels.json").read_bytes(), type=Listing)), job.patch)
    )
    held = (panel if job.patch.form is Form.PANEL else solid)(job.patch)
    held.data.materials.append(material.default_value(None))
    if job.patch.renders[0].frame.view is None:
        numpy.savez_compressed(out / "planes.npz", **{channel.value: plane for channel, plane in planes.items()})
    out.joinpath("facts.json").write_bytes(msgspec.json.encode(facts))
    for render in job.patch.renders:
        frame = render.frame
        if frame.channel is not None:
            mapped(frame.channel, planes[frame.channel], out / frame.file)
        elif frame.light is not None:
            lit(scene, frame.light.rig, render)
            shot(scene, render, out / frame.file)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["drawn"]
