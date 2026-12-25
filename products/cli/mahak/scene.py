"""Draws the patches of one job inside Blender: ours evaluated on the processor from the shaders' own source, a reference from its maps, each lit by the rigs and seen by the cameras the job states."""

from concurrent.futures import ThreadPoolExecutor
import ctypes
import json
import math
import os
from pathlib import Path
import sys

import bpy
from mathutils import Vector
import numpy

# --- [VALUES] ---------------------------------------------------------------------------

HERE = Path(sys.argv[-1]).parent
JOB = json.loads(Path(sys.argv[-1]).read_text())
OUT = HERE / JOB["out"]
LANES = 100
GRID = 1024
TRUSTED = 0.5
CARD = 0.18

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [BAKES]


class Step(ctypes.Structure):
    _fields_ = [("form", ctypes.c_void_p), ("record", ctypes.c_void_p)]


def rows_of(library, steps, across, texels, origin):
    """Evaluates a chain of stages over a square of `across` meters, 25 planes of 4 lanes with the top row first."""
    address = lambda name: ctypes.addressof(ctypes.c_char.in_dll(library, name))
    record = lambda step: next(name for name in (f"{step['stage']}_{step['record']}", f"material_{step['record']}", step["record"]) if hasattr(library, name))
    chain = (Step * len(steps))(*(Step(ctypes.cast(getattr(library, f"formed_{step['stage']}"), ctypes.c_void_p).value, address(record(step))) for step in steps))
    held = numpy.empty((LANES // 4, texels, texels, 4), numpy.float32)
    corner, size = (ctypes.c_float * 2)(*origin), ctypes.c_uint.in_dll(library, "plate_state_size").value

    def drawn(y):
        states = ctypes.create_string_buffer(size * texels + 64)
        library.plate_row(chain, len(steps), corner, ctypes.c_float(across / texels), texels, y, ctypes.c_void_p((ctypes.addressof(states) + 63) & ~63), held.ctypes.data_as(ctypes.c_void_p))

    with ThreadPoolExecutor(os.cpu_count()) as pool:
        list(pool.map(drawn, range(texels)))
    return held


def faults(channels, rows):
    """Names what makes a bake void: values that are not finite or leave the limits of their listing, a black surface, or one flat color without relief."""
    flat = rows.transpose(0, 3, 1, 2).reshape(LANES, -1)
    stored = [(channel, flat[channel["property"] : channel["property"] + channel["lanes"]]) for channel in channels if not channel["derived"]]
    seen = flat[0:3] * flat[3] * (1 - flat[7]) + flat[4:7] * flat[7]
    light = 0.2126 * seen[0] + 0.7152 * seen[1] + 0.0722 * seen[2]
    return [
        *(f"{channel['name']}: {int((~numpy.isfinite(values)).sum())} values are not finite" for channel, values in stored if not numpy.isfinite(values).all()),
        *(
            f"{channel['name']}: {float(values.min()):.4g} to {float(values.max()):.4g} leaves {channel.get('least')} to {channel.get('most')}"
            for channel, values in stored
            if numpy.isfinite(values).all() and (float(values.min()) < channel.get("least", -math.inf) - 1e-5 or float(values.max()) > channel.get("most", math.inf) + 1e-5)
        ),
        *(f"black: mean reflectance {light.mean():.4f}" for _ in range(light.mean() < 0.004 and flat[27].max() == 0 and flat[39].max() == 0)),
        *(f"flat: one color {light.mean():.3f} and {1e6 * numpy.ptp(flat[72]):.2f} um of relief" for _ in range(light.std() < 1e-4 and numpy.ptp(flat[72]) < 1e-7)),
    ]


def planes(rows):
    """Linear color, roughness and height in meters of a bake."""
    metal = rows[1, ..., 3:]
    return {"color": (1 - metal) * rows[0, ..., :3] * rows[0, ..., 3:] + metal * rows[1, ..., :3], "roughness": rows[4, ..., 0], "height": rows[18, ..., 0]}


# --- [MATERIALS]


def picture(name, values):
    image = bpy.data.images.new(name, values.shape[1], values.shape[0], alpha=True, float_buffer=True, is_data=True)
    image.alpha_mode = "CHANNEL_PACKED"
    image.pixels.foreach_set(numpy.ascontiguousarray(values[::-1], numpy.float32).ravel())
    return image


def surface(rows):
    """Builds the OpenPBR material of a bake, each varying property a texture and each constant one a value."""
    side = rows.shape[1]
    lanes = rows.transpose(0, 3, 1, 2).reshape(LANES, side, side)
    metal, moment, one = lanes[7], lanes[18:20], numpy.ones_like(lanes[7])
    stretch = numpy.clip(numpy.hypot(*moment), 0.0, 0.9999)
    turn = 0.5 * numpy.arctan2(moment[1], moment[0])
    rough = lambda at, hidden: numpy.clip(numpy.maximum(lanes[at], 0) ** 4 + lanes[hidden], 0, 1) ** 0.25
    reach = max(float(lanes[40:43].max()), 1e-9)
    slope, outer = lanes[69:71], lanes[73:75]
    colors = {
        "Base Color": (1 - metal) * lanes[0:3] * lanes[3] + metal * lanes[4:7],
        "Specular Color": (1 - metal) * lanes[12:15] + metal * lanes[8:11],
        "Transmission Color": lanes[24:27],
        "Transmission Scatter": -lanes[28:31] * numpy.log(numpy.maximum(lanes[24:27], 1e-30)),
        "Subsurface Color": lanes[36:39],
        "Subsurface Radius Scale": lanes[40:43] / reach,
        "Coat Color": lanes[44:47],
        "Fuzz Color": lanes[56:59],
        "Emission Color": lanes[64:67],
    }
    values = {
        "Base Metalness": metal,
        "Base Diffuse Roughness": lanes[11],
        "Specular Weight": lanes[15],
        "Specular Roughness": rough(16, 71),
        "Specular Roughness Anisotropy": 1 - numpy.sqrt((1 - stretch) / (1 + stretch)),
        "Specular IOR": lanes[17],
        "Geometry Opacity": lanes[23],
        "Transmission Weight": lanes[27],
        "Transmission Scatter Anisotropy": lanes[31],
        "Transmission Depth": lanes[32],
        "Subsurface Weight": lanes[39],
        "Subsurface Scatter Anisotropy": lanes[43],
        "Coat Weight": lanes[47],
        "Coat Roughness": rough(48, 75),
        "Coat IOR": lanes[49],
        "Fuzz Roughness": lanes[54],
        "Fuzz Weight": lanes[59],
        "Thin Film Weight": lanes[55],
        "Thin Film Thickness": lanes[60],
        "Thin Film IOR": lanes[61],
        "Emission Luminance": lanes[67],
    }
    material = bpy.data.materials.new("surface")
    tree = material.node_tree
    tree.nodes.clear()
    shader, output = tree.nodes.new("ShaderNodeBsdfOpenPBR"), tree.nodes.new("ShaderNodeOutputMaterial")
    tree.links.new(shader.outputs[0], output.inputs["Surface"])
    shader.inputs["Subsurface Radius"].default_value = reach

    def texture(name, held):
        node = tree.nodes.new("ShaderNodeTexImage")
        node.image, node.extension = picture(name, numpy.stack((*held, one), 2)), "EXTEND"
        return node.outputs["Color"]

    varying = [(name, held) for name, held in values.items() if numpy.ptp(held) > 1e-9]
    for name, held in values.items():
        if numpy.ptp(held) <= 1e-9:
            shader.inputs[name].default_value = float(held.flat[0])
    for at in range(0, len(varying), 3):
        group = varying[at : at + 3]
        split = tree.nodes.new("ShaderNodeSeparateColor")
        tree.links.new(texture(group[0][0], [group[channel][1] if channel < len(group) else 0 * one for channel in range(3)]), split.inputs[0])
        for channel, (name, _) in enumerate(group):
            tree.links.new(split.outputs[channel], shader.inputs[name])
    for name, held in colors.items():
        if numpy.ptp(held.reshape(3, -1), axis=1).max() <= 1e-9:
            shader.inputs[name].default_value = (*map(float, held[:, 0, 0]), 1.0)
        else:
            tree.links.new(texture(name, held), shader.inputs[name])
    if stretch.max() > 0:
        tree.links.new(texture("tangent", (numpy.cos(turn), -numpy.sin(turn), 0 * turn)), shader.inputs["Geometry Tangent"])
    if numpy.abs(slope - outer).max() > 1e-5:
        facing = numpy.stack((-slope[0], slope[1], one))
        tree.links.new(texture("facing", facing / numpy.linalg.norm(facing, axis=0)), shader.inputs["Geometry Normal"])
    low, high = float(lanes[72].min()), float(lanes[72].max())
    if high > low:
        node = tree.nodes.new("ShaderNodeTexImage")
        node.image, node.extension = picture("height", numpy.stack((*([(lanes[72] - low) / (high - low)] * 3), one), 2)), "EXTEND"
        shift = tree.nodes.new("ShaderNodeDisplacement")
        shift.inputs["Scale"].default_value, shift.inputs["Midlevel"].default_value = high - low, 1.0
        tree.links.new(node.outputs["Color"], shift.inputs["Height"])
        tree.links.new(shift.outputs[0], output.inputs["Displacement"])
        material.displacement_method = "BOTH"
    return material


def loaded(path):
    image = bpy.data.images.load(str(path), check_existing=False)
    values = numpy.empty(image.size[0] * image.size[1] * 4, numpy.float32)
    image.pixels.foreach_get(values)
    held = values.reshape(image.size[1], image.size[0], 4)[::-1]
    bpy.data.images.remove(image)
    return held


def relief_of(maps, across, stated):
    """Height in meters of the full range of a height map, as its set states it or as its normal map implies, and the level most of it lies under.

    A height map whose slopes agree with the normal map below `TRUSTED` gives false relief, and the set is drawn without displacement.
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


def photographed(maps, across, stated):
    """Builds the material of a set of maps."""
    relief, datum = relief_of(maps, across, stated)
    material = bpy.data.materials.new("reference")
    tree = material.node_tree
    shader = next(node for node in tree.nodes if node.type == "BSDF_PRINCIPLED")
    output = next(node for node in tree.nodes if node.type == "OUTPUT_MATERIAL")

    def texture(key, space):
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


def staged(across, material):
    """Opens an empty scene holding one panel of `across` meters, drawn by Cycles on the processor through the plain sRGB curve without a denoiser."""
    bpy.ops.wm.read_factory_settings(use_empty=True)
    scene = bpy.context.scene
    bpy.ops.mesh.primitive_grid_add(x_subdivisions=GRID, y_subdivisions=GRID, size=across, calc_uvs=True)
    panel = bpy.context.object
    panel.data.shade_smooth()
    panel.data.materials.append(material)
    scene.world = bpy.data.worlds.new("room")
    render = scene.render
    render.engine, scene.cycles.device, scene.cycles.samples, scene.cycles.use_denoising = "CYCLES", "CPU", JOB["samples"], False
    scene.display_settings.display_device = "sRGB"
    scene.view_settings.view_transform, scene.view_settings.look, scene.view_settings.exposure, scene.view_settings.gamma = "Standard", "None", 0.0, 1.0
    render.image_settings.file_format, render.image_settings.color_mode = "PNG", "RGB"
    render.use_persistent_data = True
    return panel


def toward(elevation, azimuth):
    return Vector((math.cos(elevation) * math.cos(azimuth), math.cos(elevation) * math.sin(azimuth), math.sin(elevation)))


def lit(rig, across, mirrored):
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


def shade(name, level):
    material = bpy.data.materials.new(name)
    shader = next(node for node in material.node_tree.nodes if node.type == "BSDF_PRINCIPLED")
    shader.inputs["Base Color"].default_value, shader.inputs["Roughness"].default_value = (level, level, level, 1.0), 1.0
    shader.inputs["Specular IOR Level"].default_value = 0.0
    return material


def shot(elevation, across, pixels, border, path):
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


def card(panel, rig, across, mirrored):
    """Reads what an 18 percent gray card facing up shows under a rig, which every picture of one kit must agree on."""
    drawn = panel.data.materials[0]
    panel.data.materials[0] = shade("card", CARD)
    lit(rig, across, mirrored)
    shot(math.pi / 2, 0.25 * across, 16, None, OUT / "card.png")
    panel.data.materials[0] = drawn
    seen = float(loaded(OUT / "card.png")[..., :3].mean())
    (OUT / "card.png").unlink()
    return seen


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


def drawn(library, channels, patch):
    """Draws one patch in each of its renders and returns what it found: faults of the bake, its relief in meters and the gray card under each light."""
    rows = rows_of(library, JOB["steps"], patch["across"], patch["texels"], patch["origin"]) if patch["maps"] is None else None
    found = [] if rows is None else faults(channels, rows)
    if rows is not None and patch.get("planes"):
        numpy.savez_compressed(OUT / patch["planes"], **planes(rows))
    if any("not finite" in fault for fault in found):
        return {"faults": found, "cards": {}}
    maps = {kind: HERE / name for kind, name in (patch["maps"] or {}).items()}
    panel = staged(patch["across"], surface(rows) if rows is not None else photographed(maps, patch["across"], patch.get("relief")))
    cards = {}
    for render in patch["renders"]:
        cards.setdefault(render["light"], card(panel, render["rig"], patch["across"], render.get("mirrored")))
        lit(render["rig"], patch["across"], render.get("mirrored"))
        shot(render["elevation"], render["across"], render["pixels"], render.get("border"), OUT / render["file"])
        print("DRAWN", render["file"], flush=True)
    return {"faults": found, "cards": cards, "relief": None if rows is None else float(numpy.ptp(rows[18, ..., 0]))}


OUT.mkdir(parents=True, exist_ok=True)
LIBRARY, CHANNELS = (ctypes.CDLL(str(Path(JOB["library"]).resolve())), json.loads(Path(JOB["channels"]).read_text())["channels"]) if JOB["steps"] else (None, [])
(OUT / "facts.json").write_text(json.dumps({"blender": bpy.app.build_hash.decode(), "patches": [drawn(LIBRARY, CHANNELS, patch) for patch in JOB["patches"]]}))
