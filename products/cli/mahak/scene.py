"""Draws one patch inside Blender: a surface formed by the shader build beside the job, or the maps beside it, lit by the rigs and seen by the cameras of its views."""

from concurrent.futures import ThreadPoolExecutor
import ctypes
from functools import lru_cache
from itertools import starmap
import math
from pathlib import Path
from typing import Final, Self

import bpy
from expression import Error, Ok
from expression.collections import seq
from mathutils import Vector
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.rna.edits import assigned
from rasm.datablocks.rna.paths import resolve_path
from rasm.mahak.evidence import digest
from rasm.mahak.grading import Channel, Form, Lamp, Light, View
from rasm.mahak.patches import Facts, Frame, Job, Patch, Relief
from rasm.materials.surfaces.fields import SurfaceFields
from rasm.materials.surfaces.outputs import install_surface
from rasm.materials.texture_maps.sets import DisplacementMap, Textured
from rasm.nodes.expressions.lowering import lower_expressions
from rasm.nodes.expressions.terms import Expr, Term
from rasm.nodes.trees.editing import emptied, tree_of
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, srgb_eotf, srgb_oetf, xyz_to_oklab
from rasm.records.faults import joined, Outcome
from rasm.textures.materials.channels import MapKind
from rasm.textures.materials.listing import Listing, Plane
from rasm.textures.materials.maps import MaterialMaps

# --- [VALUES] ---------------------------------------------------------------------------

VERTICES: Final = 1024

# --- [TYPES] ----------------------------------------------------------------------------


class Plate(msgspec.Struct, frozen=True):
    """The shaders of one design built for the processor, with the listing of what a texel holds."""

    library: ctypes.CDLL
    listing: Listing
    lanes: int
    binary: str

    @classmethod
    @lru_cache(maxsize=1)
    def open(cls, directory: Path, /) -> Self:
        """Binds the batch's compiled sample layout and point evaluator once."""
        path = directory / "plate.so"
        library = ctypes.CDLL(str(path))
        library.texels_formed.argtypes = (ctypes.c_void_p, ctypes.c_uint, ctypes.c_float, ctypes.c_void_p)
        library.texels_formed.restype = None
        listing = msgspec.json.decode((directory / "channels.json").read_bytes(), type=Listing)
        return cls(library, listing, ctypes.c_uint.in_dll(library, "sample_lanes").value, digest(path))

    def formed(self, points: NDArray[numpy.float32 | numpy.float64], width: float, /) -> Plane:
        """Evaluates the texel of `width` meters around each of `(count, 2)` points in meters, one row of lanes a point."""
        packed = numpy.ascontiguousarray(points, numpy.float32)
        texels = numpy.empty((len(packed), self.lanes), numpy.float32)
        self.library.texels_formed(packed.ctypes.data, len(packed), width, texels.ctypes.data)
        return texels

    def baked(self, patch: Patch, /) -> tuple[MaterialMaps, Plane]:
        """Evaluates rows in parallel and retains only varying planes at full resolution."""
        width = patch.across / patch.texels
        steps = (numpy.arange(patch.texels) + 0.5) * width
        columns = (patch.origin[0] + steps).astype(numpy.float32)
        stored = self.listing.stored

        def row(y: float, /) -> tuple[MaterialMaps, Plane]:
            points = numpy.column_stack((columns, numpy.full_like(columns, y)))
            lanes = self.formed(points, width)
            maps = MaterialMaps.of(self.listing, (
                (name, lanes[None, :, channel.property : channel.property + channel.lanes].copy())
                for name, channel in stored.items()
            ))
            return maps, lanes[:, -4:].copy()

        with ThreadPoolExecutor() as pool:
            rows = tuple(pool.map(row, (float(y) for y in patch.origin[1] + steps)))

        def assembled(name: str, /) -> Plane:
            planes = tuple(maps[name] for maps, _ in rows)
            first = planes[0]
            match first.shape:
                case (1, 1, _) if all(numpy.array_equal(first, plane) for plane in planes):
                    return first
                case _:
                    return numpy.concatenate(tuple(numpy.broadcast_to(plane, (1, patch.texels, plane.shape[-1])) for plane in planes))

        maps = MaterialMaps(self.listing, {name: assembled(name) for name in stored}, (patch.texels, patch.texels))
        return maps, numpy.stack([appearance for _, appearance in rows])

    def moved(self, patch: Patch, /) -> dict[str, float]:
        """Measures what a closing camera changes: the mean color between texels of 0.25, 1 and 4 mm, in shares of it, and the lightness of a texel over 16 shifts of a sixteenth of its width."""
        points = numpy.random.default_rng(1).random((64 * 64, 2), numpy.float32) * patch.across + patch.origin
        means = numpy.array([self.formed(points, width)[:, -4:-1].mean(0) for width in (0.25e-3, 1e-3, 4e-3)])
        width = patch.across / patch.texels
        shifted = [
            xyz_to_oklab(self.formed(points + (shift * width / 16.0, 0.0), width)[:, -4:-1] @ BT709_RGB_TO_XYZ.T)[..., 0] for shift in range(16)
        ]
        return {"drift": float(numpy.ptp(means, 0).max() / max(float(means.mean()), 1e-4)), "flicker": float(numpy.std(shifted, 0).mean())}

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SURFACES]


def faults(maps: MaterialMaps, color: Plane, /) -> tuple[str, ...]:
    """Names what makes a bake void: values that are not finite or leave the limits of their listing, a black surface, or one flat color without relief."""
    listed = maps.listing.channels

    def refused(name: str, plane: Plane, /) -> str | None:
        least, most = (math.copysign(math.inf, sign) if bound is None else bound for bound, sign in ((listed[name].least, -1.0), (listed[name].most, 1.0)))
        low, high = float(plane.min()), float(plane.max())
        return None if least - 1e-5 <= low <= high <= most + 1e-5 else f"{name} runs from {low:.4g} to {high:.4g}, outside {least:g} to {most:g}"

    clear = any(float(maps[name][..., 3].max()) > 0.0 for name in ("transmission_color", "subsurface_color"))
    return tuple(
        filter(
            None,
            (
                *starmap(refused, maps.values.items()),
                f"black, with a mean reflectance of {color.mean():.4f}" if color.mean() < 0.004 and not clear else None,
                "flat, one color without relief" if not {"base_color", "conductor", "height", "coat_height"} & maps.varying.keys() else None,
            ),
        )
    )


def installed(surface: Term, displacement: Term | None, thickness: Term = None, /) -> Outcome[bpy.types.Material]:
    """Makes a material of a shader and the relief that moves the mesh and shades what the mesh cannot hold."""
    return emptied(bpy.data.materials.new(__name__)).bind(lambda held: install_surface(held, surface, __name__, displacement=displacement, thickness=thickness, method="BOTH"))


def formed(plate: Plate, patch: Patch, /) -> tuple[Outcome[bpy.types.Material], dict[Channel, Plane], Facts]:
    """Bakes a patch into a material, with its color, roughness and height in meters and what makes it void."""
    maps, appearance = plate.baked(patch)
    terms = SurfaceFields.from_maps(maps, uv_map="UVMap", name="plate").outputs(1.0)
    planes = {
        Channel.COLOR: appearance[..., :3], Channel.ROUGHNESS: appearance[..., 3],
        Channel.HEIGHT: numpy.broadcast_to(maps["coat_height"][..., 0], maps.extent),
    }
    motion = plate.moved(patch) if patch.frames[0].moving else {}
    facts = Facts(faults=faults(maps, planes[Channel.COLOR]), motion=motion, settings={"binary": plate.binary})
    return installed(terms["surface"], terms["displacement"], terms.get("thickness")), planes, facts


def photographed(folder: Path, relief: Relief, /) -> tuple[Outcome[bpy.types.Material], dict[Channel, Plane], Facts]:
    """Builds the material of the maps in a folder, with the planes those maps hold."""

    def loaded(kind: MapKind, path: str, /) -> Plane:
        image = bpy.data.images.load(path, check_existing=True)
        values = numpy.empty(image.size[0] * image.size[1] * image.channels, numpy.float32)
        image.pixels.foreach_get(values)
        plane = values.reshape(image.size[1], image.size[0], image.channels)[::-1]
        return srgb_eotf(plane[..., :3]).astype(numpy.float32) if kind is MapKind.BASE_COLOR and not image.is_float else plane

    texture, unused = required(Textured.from_paths(sorted(folder.iterdir())))
    displacement = DisplacementMap(scale=relief.meters, midlevel=relief.datum) if relief.meters > 0.0 else None
    textured = msgspec.structs.replace(texture, displacement=displacement)
    selected = {MapKind.BASE_COLOR, MapKind.ROUGHNESS, MapKind.GLOSS, MapKind.DISPLACEMENT}
    images = {kind: loaded(kind, path) for kind, path in textured.maps.items() if kind in selected or selected.intersection(kind.lanes.values())}
    inputs = {role: image[..., index : index + 1] for kind, image in images.items() for index, role in kind.lanes.items() if role in selected} | images
    planes = {
        **({Channel.COLOR: inputs[MapKind.BASE_COLOR][..., :3]} if MapKind.BASE_COLOR in inputs else {}),
        **({Channel.ROUGHNESS: 1.0 - inputs[MapKind.GLOSS][..., 0]} if MapKind.GLOSS in inputs else {}),
        **({Channel.ROUGHNESS: inputs[MapKind.ROUGHNESS][..., 0]} if MapKind.ROUGHNESS in inputs else {}),
        **({Channel.HEIGHT: relief.meters * (inputs[MapKind.DISPLACEMENT][..., 0] - relief.datum)} if MapKind.DISPLACEMENT in inputs else {}),
    }
    return installed(*textured.shader()), planes, Facts(omitted=tuple(f"unused map {file.name}" for file in unused))


# --- [SCENE]


def required[T](result: Outcome[T], /) -> T:
    """Stops a render when a requested part of its scene could not be installed."""
    match result:
        case Ok(value):
            return value
        case Error(failures):
            raise RuntimeError("\n".join(fault.message for fault in failures))


def grid(across: float, /) -> NDArray[numpy.float64]:
    """Points of a square of `across` meters in the plane, row by row."""
    steps = numpy.linspace(-0.5, 0.5, VERTICES + 1) * across
    return numpy.stack(numpy.meshgrid(steps, steps), -1).reshape(-1, 2)


def meshed(points: NDArray[numpy.float64], closed: NDArray[numpy.int64], /) -> bpy.types.Mesh:
    """Makes the mesh of a grid of points facing up, its texture square filling it, with one more face around the points of `closed`."""
    first = (numpy.arange(VERTICES)[:, None] * (VERTICES + 1) + numpy.arange(VERTICES)).ravel()
    corners = numpy.concatenate(((first[:, None] + numpy.array((0, 1, VERTICES + 2, VERTICES + 1))).ravel(), closed)).astype(numpy.int32)
    starts = numpy.arange(0, 4 * len(first) + min(len(closed), 1), 4, numpy.int32)
    mesh = bpy.data.meshes.new("patch")
    mesh.vertices.add(len(points))
    mesh.vertices.foreach_set("co", memoryview(points.astype(numpy.float32).ravel()))
    mesh.loops.add(len(corners))
    mesh.loops.foreach_set("vertex_index", memoryview(corners))
    mesh.polygons.add(len(starts))
    mesh.polygons.foreach_set("loop_start", memoryview(starts))
    mesh.update(calc_edges=True)
    mesh.shade_smooth()
    mesh.uv_layers.new(name="UVMap")
    mesh.uv_layers[0].uv.foreach_set("vector", memoryview((grid(1.0)[corners] + 0.5).astype(numpy.float32).ravel()))
    return mesh


def panel(across: float, /) -> bpy.types.Mesh:
    """Makes a flat square of `across` meters."""
    return meshed(numpy.pad(grid(across), ((0, 0), (0, 1))), numpy.empty(0, numpy.int64))


def solid(across: float, /) -> bpy.types.Mesh:
    """Makes a closed slab half of `across` wide, the surface running over its rounded rim and down sides a break left uneven."""
    plane, half, radius = grid(across), 0.25 * across, 0.02 * across
    waves, turns = numpy.arange(1, 25), numpy.random.default_rng(1).uniform(0.0, math.tau, (2, 2, 24))

    def broken(axis: int, /) -> NDArray[numpy.float64]:
        along, side = plane[:, 1 - axis] / half, (plane[:, axis] > 0.0).astype(int)
        return numpy.asarray(half * (1.0 - 0.015 * numpy.abs(numpy.sin(numpy.multiply.outer(along, waves) + turns[axis, side]) / waves**0.8).sum(-1)), dtype=numpy.float64)

    edge = numpy.stack([broken(0), broken(1)], -1)
    past = numpy.maximum(numpy.abs(plane) - (edge - radius), 0.0)
    bend = numpy.minimum(past / radius, math.pi / 2.0)
    down = radius * (1.0 - numpy.cos(bend)) + numpy.maximum(past - radius * math.pi / 2.0, 0.0)
    flat = numpy.sign(plane) * (numpy.minimum(numpy.abs(plane), edge - radius) + radius * numpy.sin(bend))
    index = numpy.arange(len(plane)).reshape(VERTICES + 1, VERTICES + 1)
    rim = numpy.concatenate((index[0, :-1], index[:-1, -1], index[-1, :0:-1], index[:0:-1, 0]))
    return meshed(numpy.column_stack((flat, -numpy.minimum(down.max(-1), 0.2 * across))), rim[::-1])


def toward(elevation: float, azimuth: float, /) -> Vector:
    """Direction from the middle of the patch toward a point at an elevation above its plane and a turn around it."""
    return Vector((math.cos(elevation) * math.cos(azimuth), math.cos(elevation) * math.sin(azimuth), math.sin(elevation)))


def placed(scene: bpy.types.Scene, name: str, data: bpy.types.ID, /) -> bpy.types.Object:
    """Puts an object of its own around some data into the scene."""
    held = bpy.data.objects.new(name, data)
    scene.collection.objects.link(held)
    return held


def lit(scene: bpy.types.Scene, frame: Frame, light: Light, across: float, /) -> None:
    """Replaces the lamps and the sky of the scene by one rig, scaled so every rig puts the same light on a card facing up.

    Lamps are suns of the angle each spans, which light the whole patch alike and turn with a film.
    The first stands where the plane mirrors it into the camera in a view that asks for it.

    Raises:
        TypeError: Lamp Blender made of another type than it was asked for.
    """
    rig, shot = light.rig, frame.shot
    previous = tuple(held for held in scene.objects if held.name.startswith("lit"))
    bpy.data.batch_remove(ids=(*previous, *(held.data for held in previous if held.data is not None)))
    world = scene.world or bpy.data.worlds.new("sky")
    sky = Expr.of(bpy.types.ShaderNodeBackground, Expr.of(bpy.types.ShaderNodeBlackbody, rig.kelvin), rig.sky)
    graph = lower_expressions(bpy.types.ShaderNodeTree, Expr.of(bpy.types.ShaderNodeOutputWorld, sky))
    required(joined(lambda nodes, tree: reconcile_tree(nodes, tree, __name__), graph, emptied(world).bind(tree_of)))
    scene.world = world
    turn = shot.turn * (frame.time or 0.0) / (shot.seconds or 1.0)

    def placed_lamp(item: tuple[int, Lamp], /) -> None:
        at, lamp = item
        elevation, azimuth = (shot.elevation, math.pi / 2.0) if at == 0 and shot.mirrored else (lamp.elevation, lamp.azimuth + turn)
        match bpy.data.lights.new("lit", "SUN"):
            case bpy.types.SunLight() as sun:
                sun.energy, sun.angle, sun.use_temperature, sun.temperature = lamp.share * math.pi / max(abs(math.sin(elevation)), 0.05), lamp.width, True, lamp.kelvin
                placed(scene, "lit", sun).rotation_euler = toward(elevation, azimuth).to_track_quat("Z", "Y").to_euler()
            case refused:
                raise TypeError(refused)
    seq.iter(placed_lamp)(enumerate(rig.lamps))
    match rig.flag:
        case None:
            return
        case Lamp() as flag:
            facing, side, black = toward(flag.elevation, flag.azimuth), 2.0 * across * math.tan(flag.width / 2.0), bpy.data.meshes.new("lit")
            black.from_pydata([(-side, -side, 0.0), (side, -side, 0.0), (side, side, 0.0), (-side, side, 0.0)], (), [(0, 1, 2, 3)])
            black.materials.append(required(emptied(bpy.data.materials.new("lit"))))
            card = placed(scene, "lit", black)
            card.location, card.rotation_euler = 2.0 * across * facing, facing.to_track_quat("Z", "Y").to_euler()


def shot(scene: bpy.types.Scene, frame: Frame, light: Light, across: float, path: Path, /) -> None:
    """Traces one frame from a camera straight above the patch or `elevation` above its plane."""
    lit(scene, frame, light, across)
    camera, elevation, away = bpy.data.cameras.new("camera"), frame.shot.elevation, 3.0 * across
    camera.type = "ORTHO" if elevation >= math.pi / 2.0 else "PERSP"
    camera.ortho_scale, camera.angle = across, 2.0 * math.atan(0.5 * across / away)
    camera.clip_start, camera.clip_end = 0.01 * across, 100.0 * across
    held, at = placed(scene, "camera", camera), away * toward(elevation, -math.pi / 2.0)
    held.location, held.rotation_euler = at, at.to_track_quat("Z", "Y").to_euler()
    scene.camera = held
    scene.render.resolution_x, scene.render.resolution_y = frame.columns, frame.rows
    scene.render.filepath = str(path)
    bpy.ops.render.render(write_still=True, scene=scene.name)
    bpy.data.batch_remove(ids=(held, camera))


def mapped(channel: Channel, plane: Plane, path: Path, /) -> None:
    """Writes one plane as a picture: color through the sRGB curve, roughness as it is and height from its lowest to its highest."""
    low, high = numpy.percentile(plane, (0.5, 99.5)) if channel is Channel.HEIGHT else (0.0, 1.0)
    shown = numpy.clip((plane - low) / max(float(high - low), 1e-12), 0.0, 1.0)
    rgb = srgb_oetf(shown) if channel is Channel.COLOR else numpy.repeat(shown[..., None], 3, -1)
    image = bpy.data.images.new(channel, plane.shape[1], plane.shape[0], is_data=True)
    image.pixels.foreach_set(memoryview(numpy.dstack((rgb, numpy.ones(plane.shape[:2], numpy.float32)))[::-1].astype(numpy.float32).ravel()))
    image.file_format = "PNG"
    image.save(filepath=str(path))

# --- [RENDERING]


def rendered(here: Path, shared: Path, /) -> None:
    """Draws the patch of the job in a folder, and writes its planes and what it found beside the pictures."""
    out = shared / "out" / here.name
    out.mkdir()
    job = msgspec.json.decode(here.joinpath("job.json").read_bytes(), type=Job)
    bpy.ops.wm.read_factory_settings(use_empty=True)
    scene = bpy.data.scenes.new("patch")
    cycles: dict[str, str | int | bool] = {"device": "CPU", "use_denoising": False, "samples": 64}
    required(assigned(scene, {
        ("render", "engine"): "CYCLES",
        ("display_settings", "display_device"): "sRGB",
        ("view_settings", "view_transform"): "Standard",
        **{("cycles", name): value for name, value in cycles.items()},
    }))
    scene.render.use_persistent_data = True
    scene.render.resolution_percentage = 100
    scene.render.image_settings.file_format, scene.render.image_settings.color_mode = "PNG", "RGB"
    material, planes, facts = photographed(here / "maps", job.relief) if job.relief is not None else formed(Plate.open(shared), job.patch)
    first = job.patch.frames[0]
    mesh = (panel if first.form is Form.PANEL else solid)(job.patch.across)
    mesh.materials.append(required(material))
    placed(scene, "patch", mesh)
    seq.iter(lambda channel: numpy.save(out / f"{channel}.npy", planes[channel], allow_pickle=False))(channel for channel in planes if first.crop or first.view is View.MAPS)
    settings = {
        **{name.removeprefix("use_"): str(resolve_path(scene, ("cycles", name), coerce=True)) for name in cycles},
        "exposure": str(scene.view_settings.exposure), "gamma": str(scene.view_settings.gamma),
        "look": scene.view_settings.look, "view_transform": scene.view_settings.view_transform,
        **facts.settings,
    }
    produced = msgspec.structs.replace(
        facts, settings=settings, renderer=f"Blender {bpy.app.version_string} {bpy.app.build_hash.decode()} {scene.render.engine}",
        output_transform=scene.display_settings.display_device,
    )
    out.joinpath("facts.json").write_bytes(msgspec.json.encode(produced))

    def exposed(frame: Frame, /) -> None:
        match frame:
            case Frame(channel=Channel() as channel) if channel in planes:
                mapped(channel, planes[channel], out / frame.file)
            case Frame(light=Light() as light, width=float(width)):
                shot(scene, frame, light, width, out / frame.file)
            case _:
                return

    seq.iter(exposed)(job.patch.frames)

# --- [ENTRY_POINTS] ---------------------------------------------------------------------


def drawn(shared: str, /) -> None:
    """Shares one Blender process and compiler output across patches with separate scenes."""
    root = Path(shared)
    root.joinpath("out").mkdir()
    seq.iter(lambda folder: rendered(folder, root))(sorted(root.joinpath("jobs").iterdir()))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["drawn"]
