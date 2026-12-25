"""Draws the patches of one job inside Blender: ours evaluated on the processor from the shaders' own source, a reference from its maps, each lit by the rigs and seen by the cameras the job states.

Blender runs this file with the packages it bundles, so it reads the job as plain JSON and shares no module with the product that wrote it.
"""

from collections.abc import Callable, Mapping
from concurrent.futures import ThreadPoolExecutor
import ctypes
from functools import partial
import json
import math
import os
from pathlib import Path
import sys
from typing import Final, NotRequired, TypedDict

import bpy
from mathutils import Vector
import numpy
from numpy.typing import NDArray

# --- [TYPES] ----------------------------------------------------------------------------

type Plane = NDArray[numpy.float32]
type Bake = Mapping[str, Plane]


class Channel(TypedDict):
    """One property of a texel as the listing of the processor build states it."""

    name: str
    property: int
    lanes: int
    derived: bool
    least: NotRequired[float | None]
    most: NotRequired[float | None]


class Stage(TypedDict):
    """One stage of a chain with the record it takes."""

    stage: str
    record: str


class Lamp(TypedDict):
    """One lamp by its angles in radians, its share of the light and its color temperature."""

    elevation: float
    azimuth: float
    width: float
    share: float
    kelvin: float


class Rig(TypedDict):
    """One light: the share an even sky gives with its color temperature, lamps for the rest and a black flag."""

    illuminance: float
    sky: float
    kelvin: float
    lamps: list[Lamp]
    flag: Lamp | None


class Render(TypedDict):
    """One picture of a patch."""

    file: str
    light: str
    rig: Rig
    mirrored: float | None
    elevation: float
    across: float
    pixels: int
    border: list[float] | None


class Patch(TypedDict):
    """One square of a surface, drawn from the chain or from the maps of a set."""

    across: float
    origin: list[float]
    texels: int
    maps: dict[str, str] | None
    relief: float | None
    planes: str | None
    renders: list[Render]


class Job(TypedDict):
    """What one sandbox draws."""

    library: str
    channels: str
    out: str
    samples: int
    steps: list[Stage]
    patches: list[Patch]


class Found(TypedDict):
    """What drawing one patch found: the void causes of its bake and what a gray card showed under each light."""

    faults: list[str]
    cards: dict[str, float]


class Step(ctypes.Structure):
    """One stage as the processor build takes it: the function that forms a row of states and the record it reads."""

    _fields_ = (("form", ctypes.c_void_p), ("record", ctypes.c_void_p))


# --- [VALUES] ---------------------------------------------------------------------------

HERE: Final = Path(sys.argv[-1]).parent
JOB: Final[Job] = json.loads(Path(sys.argv[-1]).read_text(encoding="utf-8"))
OUT: Final = HERE / JOB["out"]
GRID: Final = 1024
TRUSTED: Final = 0.5

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [BAKES]


def baked(library: ctypes.CDLL, channels: list[Channel], steps: list[Stage], across: float, texels: int, origin: list[float], /) -> Bake:
    """Evaluates a chain of stages over a square of `across` meters and returns each stored property by its name in the listing, lanes first and the top row first."""
    stored = [channel for channel in channels if not channel["derived"]]
    count = -(-max(channel["property"] + channel["lanes"] for channel in stored) // 4)

    def record(step: Stage, /) -> int:
        names = (f"{step['stage']}_{step['record']}", f"material_{step['record']}", step["record"])
        match next(filter(partial(hasattr, library), names), None):
            case None:
                raise LookupError(f"The build holds no record {step['record']} of {step['stage']}, so its presets did not compile")
            case named:
                return ctypes.addressof(ctypes.c_char.in_dll(library, named))

    chain = (Step * len(steps))(*(Step(ctypes.cast(getattr(library, f"formed_{step['stage']}"), ctypes.c_void_p).value, record(step)) for step in steps))
    rows = numpy.empty((count, texels, texels, 4), numpy.float32)
    corner, size = (ctypes.c_float * 2)(*origin), ctypes.c_uint.in_dll(library, "plate_state_size").value

    def drawn(y: int, /) -> None:
        states = ctypes.create_string_buffer(size * texels + 64)
        library.plate_row(chain, len(steps), corner, ctypes.c_float(across / texels), texels, y, ctypes.c_void_p((ctypes.addressof(states) + 63) & ~63), rows.ctypes.data_as(ctypes.c_void_p))

    with ThreadPoolExecutor(os.cpu_count()) as pool:
        for y in range(texels):
            pool.submit(drawn, y)
    lanes = rows.transpose(0, 3, 1, 2).reshape(4 * count, texels, texels)
    return {channel["name"]: lanes[channel["property"] : channel["property"] + channel["lanes"]] for channel in stored}


def seen(held: Bake, /) -> Plane:
    """Color a surface shows: its body by its weight, or its conductor where it is metal."""
    metal = held["metalness"][0]
    return numpy.asarray((1 - metal) * held["base"][:3] * held["base"][3] + metal * held["conductor"][:3], numpy.float32)


def faults(channels: list[Channel], held: Bake, /) -> list[str]:
    """Names what makes a bake void: values that are not finite or leave the limits of their listing, a black surface, or one flat color without relief."""
    limited = [(channel, held[channel["name"]]) for channel in channels if channel["name"] in held]
    light = numpy.tensordot((0.2126, 0.7152, 0.0722), seen(held), 1)

    def low(channel: Channel, /) -> float:
        return -math.inf if channel.get("least") is None else float(channel.get("least") or 0.0)

    def high(channel: Channel, /) -> float:
        return math.inf if channel.get("most") is None else float(channel.get("most") or 0.0)

    dark = bool(light.mean() < 0.004 and held["transmission"][3].max() == 0 and held["subsurface"][3].max() == 0)
    level = bool(light.std() < 1e-4 and numpy.ptp(held["coat_height"]) < 1e-7)
    return [
        *(f"{channel['name']}: {int((~numpy.isfinite(values)).sum())} values are not finite" for channel, values in limited if not numpy.isfinite(values).all()),
        *(
            f"{channel['name']}: {float(values.min()):.4g} to {float(values.max()):.4g} leaves {low(channel)} to {high(channel)}"
            for channel, values in limited
            if numpy.isfinite(values).all() and (float(values.min()) < low(channel) - 1e-5 or float(values.max()) > high(channel) + 1e-5)
        ),
        *(f"black: mean reflectance {light.mean():.4f}" for _ in range(dark)),
        *(f"flat: one color {light.mean():.3f} and {1e6 * numpy.ptp(held['coat_height']):.2f} um of relief" for _ in range(level)),
    ]


def planes(held: Bake, /) -> Mapping[str, Plane]:
    """Linear color, roughness and height in meters of a bake."""
    return {"color": seen(held).transpose(1, 2, 0), "roughness": held["roughness"][0], "height": held["coat_height"][0]}


# --- [MATERIALS]


def picture(name: str, values: Plane, /) -> bpy.types.Image:
    """Makes a float image of data from planes with the top row first."""
    image = bpy.data.images.new(name, values.shape[1], values.shape[0], alpha=True, float_buffer=True, is_data=True)
    image.alpha_mode = "CHANNEL_PACKED"
    image.pixels.foreach_set(numpy.ascontiguousarray(values[::-1], numpy.float32).ravel())
    return image


def surface(held: Bake, /) -> bpy.types.Material:
    """Builds the OpenPBR material of a bake, each varying property a texture and each constant one a value."""
    metal, moment, one = held["metalness"][0], held["anisotropy"], numpy.ones_like(held["metalness"][0])
    stretch = numpy.clip(numpy.hypot(*moment), 0.0, 0.9999)
    turn = 0.5 * numpy.arctan2(moment[1], moment[0])
    rough: Callable[[str, str], Plane] = lambda gloss, hidden: numpy.clip(numpy.maximum(held[gloss][0], 0) ** 4 + held[hidden][0], 0, 1) ** 0.25
    reach = max(float(held["subsurface_radius"][:3].max()), 1e-9)
    slope, outer, height = held["slope"], held["coat_slope"], held["coat_height"][0]
    colors = {
        "Base Color": seen(held),
        "Specular Color": (1 - metal) * held["specular"][:3] + metal * held["edge_tint"],
        "Transmission Color": held["transmission"][:3],
        "Transmission Scatter": -held["scattering"][:3] * numpy.log(numpy.maximum(held["transmission"][:3], 1e-30)),
        "Subsurface Color": held["subsurface"][:3],
        "Subsurface Radius Scale": held["subsurface_radius"][:3] / reach,
        "Coat Color": held["coat"][:3],
        "Fuzz Color": held["fuzz"][:3],
        "Emission Color": held["emission"][:3],
    }
    values = {
        "Base Metalness": metal,
        "Base Diffuse Roughness": held["diffuse_roughness"][0],
        "Specular Weight": held["specular"][3],
        "Specular Roughness": rough("roughness", "slope_variance"),
        "Specular Roughness Anisotropy": 1 - numpy.sqrt((1 - stretch) / (1 + stretch)),
        "Specular IOR": held["ior"][0],
        "Geometry Opacity": held["opacity"][0],
        "Transmission Weight": held["transmission"][3],
        "Transmission Scatter Anisotropy": held["scattering"][3],
        "Transmission Depth": held["transmission_depth"][0],
        "Subsurface Weight": held["subsurface"][3],
        "Subsurface Scatter Anisotropy": held["subsurface_radius"][3],
        "Coat Weight": held["coat"][3],
        "Coat Roughness": rough("coat_roughness", "coat_slope_variance"),
        "Coat IOR": held["coat_ior"][0],
        "Fuzz Roughness": held["fuzz_roughness"][0],
        "Fuzz Weight": held["fuzz"][3],
        "Thin Film Weight": held["film_weight"][0],
        "Thin Film Thickness": held["film_thickness"][0],
        "Thin Film IOR": held["film_ior"][0],
        "Emission Luminance": held["emission"][3],
    }
    material = bpy.data.materials.new("surface")
    tree = material.node_tree
    tree.nodes.clear()
    shader, output = tree.nodes.new("ShaderNodeBsdfOpenPBR"), tree.nodes.new("ShaderNodeOutputMaterial")
    tree.links.new(shader.outputs[0], output.inputs["Surface"])
    shader.inputs["Subsurface Radius"].default_value = reach

    def texture(name: str, lanes: tuple[Plane, ...] | Plane, /) -> bpy.types.NodeSocket:
        node = tree.nodes.new("ShaderNodeTexImage")
        node.image, node.extension = picture(name, numpy.stack((*lanes, one), 2)), "EXTEND"
        return node.outputs["Color"]

    varying = [(name, plane) for name, plane in values.items() if numpy.ptp(plane) > 1e-9]
    for name, plane in values.items():
        if numpy.ptp(plane) <= 1e-9:
            shader.inputs[name].default_value = float(plane.flat[0])
    for at in range(0, len(varying), 3):
        group = varying[at : at + 3]
        split = tree.nodes.new("ShaderNodeSeparateColor")
        tree.links.new(texture(group[0][0], tuple(group[channel][1] if channel < len(group) else 0 * one for channel in range(3))), split.inputs[0])
        for channel, (name, _) in enumerate(group):
            tree.links.new(split.outputs[channel], shader.inputs[name])
    for name, color in colors.items():
        if numpy.ptp(color.reshape(3, -1), axis=1).max() <= 1e-9:
            shader.inputs[name].default_value = (*map(float, color[:, 0, 0]), 1.0)
        else:
            tree.links.new(texture(name, color), shader.inputs[name])
    if stretch.max() > 0:
        tree.links.new(texture("tangent", (numpy.cos(turn), -numpy.sin(turn), 0 * turn)), shader.inputs["Geometry Tangent"])
    if numpy.abs(slope - outer).max() > 1e-5:
        facing = numpy.stack((-slope[0], slope[1], one))
        tree.links.new(texture("facing", facing / numpy.linalg.norm(facing, axis=0)), shader.inputs["Geometry Normal"])
    low, high = float(height.min()), float(height.max())
    if high > low:
        node = tree.nodes.new("ShaderNodeTexImage")
        node.image, node.extension = picture("height", numpy.stack((*([(height - low) / (high - low)] * 3), one), 2)), "EXTEND"
        shift = tree.nodes.new("ShaderNodeDisplacement")
        shift.inputs["Scale"].default_value, shift.inputs["Midlevel"].default_value = high - low, 1.0
        tree.links.new(node.outputs["Color"], shift.inputs["Height"])
        tree.links.new(shift.outputs[0], output.inputs["Displacement"])
        material.displacement_method = "BOTH"
    return material


def loaded(path: Path, /) -> Plane:
    """Reads an image as rows of red, green, blue and alpha with the top row first."""
    image = bpy.data.images.load(str(path), check_existing=False)
    values = numpy.empty(image.size[0] * image.size[1] * 4, numpy.float32)
    image.pixels.foreach_get(values)
    held = values.reshape(image.size[1], image.size[0], 4)[::-1]
    bpy.data.images.remove(image)
    return held


def relief_of(maps: Mapping[str, Path], across: float, stated: float | None, /) -> tuple[float, float]:
    """Height in meters of the full range of a height map, as its set states it or as its normal map implies, and the level most of it lies under.

    A height map whose slopes agree with the normal map below `TRUSTED` gives false relief, and the set is drawn without displacement.

    Returns:
        Meters the full range of the height map stands for, 0 for false relief, and the level between 0 and 1 the surface lies under.
    """
    if not (maps.get("height") and maps.get("normal")):
        return stated or 0.0, 1.0
    height, normal = (loaded(maps[key]) for key in ("height", "normal"))
    side = min(*height.shape[:2], *normal.shape[:2])
    level, facing = height[:side, :side, 0], 2 * normal[:side, :side, :2] - 1
    inside, step = (slice(1, -1), slice(1, -1)), 2 * across / side
    rise = numpy.stack([(numpy.roll(level, -1, 1) - numpy.roll(level, 1, 1))[inside] / step, (numpy.roll(level, 1, 0) - numpy.roll(level, -1, 0))[inside] / step])
    lean = -facing[inside].transpose(2, 0, 1) / numpy.sqrt(numpy.maximum(1 - (facing[inside] ** 2).sum(2), 0.04))
    agreement = float((rise * lean).sum() / max(float(numpy.sqrt((rise**2).sum() * (lean**2).sum())), 1e-30))
    relief = stated or float((rise * lean).sum() / max(float((rise**2).sum()), 1e-30))
    return (relief if agreement > TRUSTED else 0.0), float(numpy.percentile(level, 99.8))


def photographed(maps: Mapping[str, Path], across: float, stated: float | None, /) -> bpy.types.Material:
    """Builds the material of a set of maps."""
    relief, datum = relief_of(maps, across, stated)
    material = bpy.data.materials.new("reference")
    tree = material.node_tree
    shader = next(node for node in tree.nodes if node.type == "BSDF_PRINCIPLED")
    output = next(node for node in tree.nodes if node.type == "OUTPUT_MATERIAL")

    def texture(key: str, space: str, /) -> bpy.types.NodeSocket:
        node = tree.nodes.new("ShaderNodeTexImage")
        node.image = bpy.data.images.load(str(maps[key]))
        node.image.colorspace_settings.name, node.interpolation, node.extension = space, "Cubic", "EXTEND"
        return node.outputs["Color"]

    if maps.get("base"):
        tree.links.new(texture("base", "sRGB"), shader.inputs["Base Color"])
    if maps.get("rough"):
        tree.links.new(texture("rough", "Non-Color"), shader.inputs["Roughness"])
    elif maps.get("gloss"):
        node = tree.nodes.new("ShaderNodeInvert")
        tree.links.new(texture("gloss", "Non-Color"), node.inputs["Color"])
        tree.links.new(node.outputs[0], shader.inputs["Roughness"])
    if maps.get("metal"):
        tree.links.new(texture("metal", "Non-Color"), shader.inputs["Metallic"])
    if maps.get("height") and relief > 0:
        shift = tree.nodes.new("ShaderNodeDisplacement")
        shift.inputs["Scale"].default_value, shift.inputs["Midlevel"].default_value = relief, datum
        tree.links.new(texture("height", "Non-Color"), shift.inputs["Height"])
        tree.links.new(shift.outputs[0], output.inputs["Displacement"])
        material.displacement_method = "DISPLACEMENT" if maps.get("normal") else "BOTH"
    if maps.get("normal"):
        node = tree.nodes.new("ShaderNodeNormalMap")
        tree.links.new(texture("normal", "Non-Color"), node.inputs["Color"])
        tree.links.new(node.outputs[0], shader.inputs["Normal"])
    return material


# --- [SCENE]


def staged(across: float, /) -> bpy.types.Object:
    """Opens an empty scene holding one panel of `across` meters, drawn by Cycles on the processor through the plain sRGB curve without a denoiser."""
    bpy.ops.wm.read_factory_settings(use_empty=True)
    scene = bpy.context.scene
    bpy.ops.mesh.primitive_grid_add(x_subdivisions=GRID, y_subdivisions=GRID, size=across, calc_uvs=True)
    panel = bpy.context.object
    panel.data.shade_smooth()
    scene.world = bpy.data.worlds.new("room")
    render = scene.render
    render.engine, scene.cycles.device, scene.cycles.samples, scene.cycles.use_denoising = "CYCLES", "CPU", JOB["samples"], False
    scene.display_settings.display_device = "sRGB"
    scene.view_settings.view_transform, scene.view_settings.look, scene.view_settings.exposure, scene.view_settings.gamma = "Standard", "None", 0.0, 1.0
    render.image_settings.file_format, render.image_settings.color_mode = "PNG", "RGB"
    render.use_persistent_data = True
    return panel


def toward(elevation: float, azimuth: float, /) -> Vector:
    """Direction from the middle of the panel toward a point at an elevation above its plane and a turn around it."""
    return Vector((math.cos(elevation) * math.cos(azimuth), math.cos(elevation) * math.sin(azimuth), math.sin(elevation)))


def lit(rig: Rig, across: float, mirrored: float | None, /) -> None:
    """Replaces the lights of the scene by one rig, scaled so every rig puts the same light on a card facing up.

    Lamps are suns of the angle each spans, which light the whole panel alike. `mirrored` gives the height at which the first lamp mirrors into the camera.
    """
    scene = bpy.context.scene
    for held in [item for item in scene.objects if item.type == "LIGHT" or item.name.startswith("flag")]:
        bpy.data.objects.remove(held)
    tree = scene.world.node_tree
    background = next(node for node in tree.nodes if node.type == "BACKGROUND")
    tint = tree.nodes.get("tint") or tree.nodes.new("ShaderNodeBlackbody")
    tint.name = "tint"
    tint.inputs[0].default_value = rig["kelvin"]
    tree.links.new(tint.outputs[0], background.inputs[0])
    background.inputs[1].default_value = rig["sky"]
    for at, lamp in enumerate(rig["lamps"]):
        elevation, azimuth = (mirrored, math.pi / 2) if at == 0 and mirrored is not None else (lamp["elevation"], lamp["azimuth"])
        sun = bpy.data.lights.new("lamp", "SUN")
        sun.energy, sun.angle = lamp["share"] * math.pi / max(math.sin(elevation), 0.05), lamp["width"]
        sun.use_temperature, sun.temperature = True, lamp["kelvin"]
        held = bpy.data.objects.new("lamp", sun)
        held.rotation_euler = (-toward(elevation, azimuth)).to_track_quat("-Z", "Y").to_euler()
        scene.collection.objects.link(held)
    if rig.get("flag"):
        flag, away = rig["flag"], 2.0 * across
        bpy.ops.mesh.primitive_plane_add(size=2.0 * away * math.tan(flag["width"] / 2), location=away * toward(flag["elevation"], flag["azimuth"]))
        card = bpy.context.object
        card.name, card.rotation_euler = "flag", toward(flag["elevation"], flag["azimuth"]).to_track_quat("Z", "Y").to_euler()
        card.data.materials.append(shade("black", 0.0))


def shade(name: str, level: float, /) -> bpy.types.Material:
    """Makes a matte gray material of one level."""
    material = bpy.data.materials.new(name)
    shader = next(node for node in material.node_tree.nodes if node.type == "BSDF_PRINCIPLED")
    shader.inputs["Base Color"].default_value, shader.inputs["Roughness"].default_value = (level, level, level, 1.0), 1.0
    shader.inputs["Specular IOR Level"].default_value = 0.0
    return material


def shot(elevation: float, across: float, pixels: int, border: list[float] | None, path: Path, /) -> None:
    """Renders the panel from a camera in front of it or `elevation` above its plane, whole or the part `border` names, into a file."""
    scene = bpy.context.scene
    for held in [item for item in scene.objects if item.type == "CAMERA"]:
        bpy.data.objects.remove(held)
    camera = bpy.data.objects.new("camera", bpy.data.cameras.new("camera"))
    away = 3.0 * across
    camera.location = away * toward(elevation, -math.pi / 2)
    camera.rotation_euler = (-camera.location).to_track_quat("-Z", "Y").to_euler()
    if elevation >= math.pi / 2 - 1e-6:
        camera.data.type, camera.data.ortho_scale = "ORTHO", across
    else:
        camera.data.sensor_fit, camera.data.angle = "HORIZONTAL", 2.0 * math.atan(0.5 * across / away)
    camera.data.clip_start, camera.data.clip_end = 0.01 * across, 100.0 * across
    scene.collection.objects.link(camera)
    scene.camera = camera
    render = scene.render
    render.resolution_x = render.resolution_y = pixels
    render.use_border = render.use_crop_to_border = border is not None
    if border is not None:
        render.border_min_x, render.border_min_y, render.border_max_x, render.border_max_y = border
    render.filepath = str(path)
    bpy.ops.render.render(write_still=True)


def card(panel: bpy.types.Object, rig: Rig, across: float, mirrored: float | None, /) -> float:
    """Reads what an 18 percent gray card facing up shows under a rig, which every picture of one kit must agree on."""
    drawn = panel.data.materials[0]
    panel.data.materials[0] = shade("card", 0.18)
    lit(rig, across, mirrored)
    shot(math.pi / 2, 0.25 * across, 16, None, OUT / "card.png")
    panel.data.materials[0] = drawn
    seen = float(loaded(OUT / "card.png")[..., :3].mean())
    (OUT / "card.png").unlink()
    return seen


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


def drawn(library: ctypes.CDLL | None, channels: list[Channel], patch: Patch, /) -> Found:
    """Draws one patch in each of its renders and returns what it found: faults of the bake and the gray card under each light."""
    held = baked(library, channels, JOB["steps"], patch["across"], patch["texels"], patch["origin"]) if patch["maps"] is None else None
    found = [] if held is None else faults(channels, held)
    if held is not None and patch.get("planes"):
        numpy.savez_compressed(OUT / patch["planes"], **planes(held))
    if held is not None and not all(numpy.isfinite(values).all() for values in held.values()):
        return {"faults": found, "cards": {}}
    maps = {kind: HERE / name for kind, name in (patch["maps"] or {}).items()}
    panel = staged(patch["across"])
    panel.data.materials.append(surface(held) if held is not None else photographed(maps, patch["across"], patch.get("relief")))
    cards = {}
    for render in patch["renders"]:
        cards.setdefault(render["light"], card(panel, render["rig"], patch["across"], render.get("mirrored")))
        lit(render["rig"], patch["across"], render.get("mirrored"))
        shot(render["elevation"], render["across"], render["pixels"], render.get("border"), OUT / render["file"])
        sys.stdout.write(f"DRAWN {render['file']}\n")
        sys.stdout.flush()
    return {"faults": found, "cards": cards}


def main() -> None:
    """Draws every patch of the job and writes what it found beside the pictures."""
    OUT.mkdir(parents=True, exist_ok=True)
    library, channels = (ctypes.CDLL(str(Path(JOB["library"]).resolve())), json.loads(Path(JOB["channels"]).read_text(encoding="utf-8"))["channels"]) if JOB["steps"] else (None, [])
    (OUT / "facts.json").write_text(json.dumps({"blender": bpy.app.build_hash.decode(), "patches": [drawn(library, channels, patch) for patch in JOB["patches"]]}), encoding="utf-8")


main()
