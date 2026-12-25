"""Lights surface rows and reference maps in one scene and lays them out on a sheet."""

import functools
import hashlib
import json
import math
from pathlib import Path
import sys

import bpy
import numpy
from mathutils import Vector

work = Path(sys.argv[-1]).parent
PIXELS, SAMPLES = 960, 64
CARD = 0.18
WIDE = 1.0
TRUSTED = 0.5
KEPT = Path.home() / ".local/share/plates/references"
VIEWS = {"arm": ("whole", (0, 0, 3), (0, 0, 0)), "hand": ("close", (0, 0, 3), (0, 0, 0)), "grazing": ("whole", (-0.16, -0.50, 0.34), (0, -0.06, 0), 50.0)}
EMPTY = numpy.array((0.055, 0.055, 0.06, 1.0), numpy.float32)


def picture(name, values):
    side = values.shape[:2]
    image = bpy.data.images.new(name, side[1], side[0], alpha=True, float_buffer=True, is_data=True)
    image.alpha_mode = "CHANNEL_PACKED"
    image.pixels.foreach_set(numpy.ascontiguousarray(values[::-1], numpy.float32).ravel())
    return image


def surface(rows, relief_only=False):
    side = rows.shape[1]
    lanes = rows.transpose(0, 3, 1, 2).reshape(-1, side, side)
    metal = lanes[7]
    moment = lanes[18:20]
    stretch = numpy.clip(numpy.hypot(*moment), 0.0, 0.9999)
    turn = 0.5 * numpy.arctan2(moment[1], moment[0])
    rough = lambda at, hidden: numpy.clip(numpy.maximum(lanes[at], 0) ** 4 + lanes[hidden], 0, 1) ** 0.25
    clear = numpy.maximum(lanes[24:27], 1e-30)
    one = numpy.ones_like(metal)
    reach = max(float(lanes[40:43].max()), 1e-9)
    slope, outer = lanes[69:71], lanes[73:75]
    colors = {
        "Base Color": (1 - metal) * lanes[0:3] * lanes[3] + metal * lanes[4:7],
        "Specular Color": (1 - metal) * lanes[12:15] + metal * lanes[8:11],
        "Transmission Color": lanes[24:27],
        "Transmission Scatter": -lanes[28:31] * numpy.log(clear),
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
        node.image = picture(name, numpy.stack((*held, one), 2))
        return node.outputs["Color"]

    varying = []
    for name, held in values.items():
        if name not in shader.inputs:
            print("NO SOCKET", name)
        elif numpy.ptp(held) <= 1e-9:
            shader.inputs[name].default_value = float(held.flat[0])
        else:
            varying.append((name, held))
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
    raised(tree, output, lanes[72], material)
    return material


def raised(tree, output, height, material):
    low, high = float(height.min()), float(height.max())
    if high > low:
        node = tree.nodes.new("ShaderNodeTexImage")
        node.image = picture("height", numpy.stack((*([(height - low) / (high - low)] * 3), numpy.ones_like(height)), 2))
        shift = tree.nodes.new("ShaderNodeDisplacement")
        shift.inputs["Scale"].default_value, shift.inputs["Midlevel"].default_value = high - low, 1.0
        tree.links.new(node.outputs["Color"], shift.inputs["Height"])
        tree.links.new(shift.outputs[0], output.inputs["Displacement"])
        material.displacement_method = "BOTH"


def maps_of(folder):
    words = {"base": ("basecolor", "albedo", "diff", "_col", "color"), "rough": ("rough",), "gloss": ("gloss",), "metal": ("metallic", "metalness"), "normal": ("normal", "_nrm", "nor_gl"), "height": ("disp", "height")}
    files = [file for file in Path(folder).iterdir() if file.suffix.lower() in {".png", ".jpg", ".jpeg", ".tif", ".tiff", ".exr"} and not file.stem.lower().startswith("preview")]
    return {key: next((file for name in names for file in files if name in file.stem.lower()), None) for key, names in words.items()}


def relief_of(found, extent):
    """Height in meters of the full range of a height map by its normal map, how far their slopes agree, and the level most of it lies under."""
    if not (found["height"] and found["normal"]):
        return 0.0, 0.0, 1.0
    height, normal = (loaded(found[key]) for key in ("height", "normal"))
    side = min(*height.shape[:2], *normal.shape[:2])
    level, facing = height[:side, :side, 0], 2 * normal[:side, :side, :2] - 1
    inside, step = (slice(1, -1), slice(1, -1)), 2 * extent / side
    rise = numpy.stack([(numpy.roll(level, -1, 1) - numpy.roll(level, 1, 1))[inside] / step, (numpy.roll(level, 1, 0) - numpy.roll(level, -1, 0))[inside] / step])
    lean = -facing[inside].transpose(2, 0, 1) / numpy.sqrt(numpy.maximum(1 - (facing[inside] ** 2).sum(2), 0.04))
    low, high = numpy.percentile(level, (0.2, 99.8))
    agreement = float((rise * lean).sum() / max(float(numpy.sqrt((rise**2).sum() * (lean**2).sum())), 1e-30))
    relief = float((rise * lean).sum() / max(float((rise**2).sum()), 1e-30))
    trusted = agreement > TRUSTED
    print(f"REFERENCE {Path(found['height']).parent.parent.name}: " + (f"relief {1e3 * relief * (high - low):.2f} mm" if trusted else "relief unknown, drawn without displacement") + f", height and normal map agree at {agreement:.2f}", flush=True)
    return relief if trusted else 0.0, agreement, float(high)


def photographed(folder, extent):
    found = maps_of(folder)
    relief, _, datum = relief_of(found, extent)
    material = bpy.data.materials.new("reference")
    tree = material.node_tree
    shader = next(node for node in tree.nodes if node.type == "BSDF_PRINCIPLED")
    output = next(node for node in tree.nodes if node.type == "OUTPUT_MATERIAL")

    def texture(key, color=False):
        node = tree.nodes.new("ShaderNodeTexImage")
        node.image = bpy.data.images.load(str(found[key]))
        node.image.colorspace_settings.name = "sRGB" if color else "Non-Color"
        node.interpolation = "Cubic"
        return node.outputs["Color"]

    if found["base"]:
        tree.links.new(texture("base", True), shader.inputs["Base Color"])
    if found["rough"]:
        tree.links.new(texture("rough"), shader.inputs["Roughness"])
    elif found["gloss"]:
        node = tree.nodes.new("ShaderNodeInvert")
        tree.links.new(texture("gloss"), node.inputs["Color"])
        tree.links.new(node.outputs[0], shader.inputs["Roughness"])
    if found["metal"]:
        tree.links.new(texture("metal"), shader.inputs["Metallic"])
    if found["height"] and relief > 0:
        shift = tree.nodes.new("ShaderNodeDisplacement")
        shift.inputs["Scale"].default_value, shift.inputs["Midlevel"].default_value = relief, datum
        tree.links.new(texture("height"), shift.inputs["Height"])
        tree.links.new(shift.outputs[0], output.inputs["Displacement"])
        material.displacement_method = "DISPLACEMENT" if found["normal"] else "BOTH"
    if found["normal"]:
        node = tree.nodes.new("ShaderNodeNormalMap")
        tree.links.new(texture("normal"), node.inputs["Color"])
        tree.links.new(node.outputs[0], shader.inputs["Normal"])
    return material


def staged(size, exposure=None):
    points = 2 * PIXELS if size >= WIDE else PIXELS
    exposure = exposed() if exposure is None else exposure
    bpy.ops.wm.read_factory_settings(use_empty=True)
    scene = bpy.context.scene
    bpy.ops.mesh.primitive_grid_add(x_subdivisions=points, y_subdivisions=points, size=size, calc_uvs=True)
    panel = bpy.context.object
    panel.data.shade_smooth()
    world = bpy.data.worlds.new("room")
    scene.world = world
    sky = world.node_tree.nodes.new("ShaderNodeTexEnvironment")
    sky.image = bpy.data.images.load(str(Path(bpy.utils.resource_path("LOCAL")) / "datafiles/studiolights/world/interior.exr"))
    background = next(node for node in world.node_tree.nodes if node.type == "BACKGROUND")
    world.node_tree.links.new(sky.outputs[0], background.inputs[0])
    background.inputs[1].default_value = 0.55
    for at, power, width in (((-1.5, 1.0, 0.75), 62.0, 0.35), ((1.2, 1.3, 1.5), 14.0, 1.6)):
        lamp = bpy.data.lights.new("lamp", "AREA")
        lamp.energy, lamp.size = power * size**2, width * size
        held = bpy.data.objects.new("lamp", lamp)
        held.location = Vector(at) * size
        held.rotation_euler = (-held.location).to_track_quat("-Z", "Y").to_euler()
        scene.collection.objects.link(held)
    render = scene.render
    render.engine, scene.cycles.device, scene.cycles.samples, scene.cycles.use_denoising = "CYCLES", "CPU", SAMPLES, False
    render.resolution_x = render.resolution_y = PIXELS
    scene.view_settings.view_transform = "Standard"
    scene.view_settings.exposure = exposure
    render.image_settings.file_format = "PNG"
    render.use_persistent_data = True
    return panel


@functools.cache
def exposed():
    """Exposure at which a gray card lying in place of the material reads its own reflectance"""
    panel = staged(1.0, 0.0)
    card = bpy.data.materials.new("card")
    shader = next(node for node in card.node_tree.nodes if node.type == "BSDF_PRINCIPLED")
    shader.inputs["Base Color"].default_value, shader.inputs["Specular IOR Level"].default_value = (CARD, CARD, CARD, 1.0), 0.0
    panel.data.materials.append(card)
    seen = float(shot(1.0, *VIEWS["arm"][1:])[..., :3].mean())
    light = seen / 12.92 if seen <= 0.04045 else ((seen + 0.055) / 1.055) ** 2.4
    return math.log2(CARD / light)


def shot(size, at, target, lens=None):
    scene = bpy.context.scene
    camera = bpy.data.objects.new("camera", bpy.data.cameras.new("camera"))
    camera.location = Vector(at) * size
    camera.rotation_euler = (Vector(target) * size - camera.location).to_track_quat("-Z", "Y").to_euler()
    if lens is None:
        camera.data.type, camera.data.ortho_scale = "ORTHO", 0.96 * size
    else:
        camera.data.lens = lens
    camera.data.clip_start = 0.001 * size
    scene.collection.objects.link(camera)
    scene.camera = camera
    scene.render.filepath = str(work / ".view.png")
    bpy.ops.render.render(write_still=True)
    return loaded(scene.render.filepath)


def loaded(path):
    image = bpy.data.images.load(str(path), check_existing=False)
    values = numpy.empty(image.size[0] * image.size[1] * 4, numpy.float32)
    image.pixels.foreach_get(values)
    held = values.reshape(image.size[1], image.size[0], 4)[::-1]
    bpy.data.images.remove(image)
    return held


def fitted(values):
    side = values.shape[0]
    at = (numpy.arange(PIXELS) * side) // PIXELS
    held = values[numpy.ix_(at, at)]
    held = numpy.repeat(held[..., None], 3, 2) if held.ndim == 2 else held
    return numpy.concatenate((held, numpy.ones((PIXELS, PIXELS, 1), numpy.float32)), 2).astype(numpy.float32)


def encoded(linear):
    linear = numpy.clip(linear, 0, 1)
    return numpy.where(linear <= 0.0031308, 12.92 * linear, 1.055 * linear ** (1 / 2.4) - 0.055)


def leveled(height):
    low, high = numpy.percentile(height, (0.5, 99.5))
    return numpy.clip((height - low) / max(high - low, 1e-12), 0, 1)


def flat_maps(rows):
    lanes = rows.transpose(0, 3, 1, 2).reshape(-1, rows.shape[1], rows.shape[1])
    color = ((1 - lanes[7]) * lanes[0:3] * lanes[3] + lanes[7] * lanes[4:7]) * lanes[23] + CARD * (1 - lanes[23])
    if rows.shape[1] >= 2 * PIXELS:
        color, lanes = (held.reshape(len(held), held.shape[1] // 2, 2, -1, 2).mean((2, 4)) for held in (color, lanes))
    return fitted(encoded(color.transpose(1, 2, 0))), fitted(numpy.clip(lanes[16], 0, 1)), fitted(leveled(lanes[72]))


def reference_maps(folder):
    found = maps_of(folder)
    square = lambda held: held[: min(held.shape[:2]), : min(held.shape[:2]), :3]
    of = lambda key, change: fitted(change(square(loaded(found[key])))) if found[key] else numpy.broadcast_to(EMPTY, (PIXELS, PIXELS, 4))
    return of("base", lambda held: held), of("rough", lambda held: held[..., 0]), of("height", lambda held: leveled(held[..., 0]))


def lit(size, make, view):
    panel = staged(size)
    panel.data.materials.append(make())
    return shot(size, *VIEWS[view][1:])


def compared(folder, size, view):
    """The reference in the same light, kept between jobs under its files, its size and this scene"""
    held = hashlib.sha256(Path(__file__).read_bytes() + f"{size} {view}".encode())
    for file in sorted(folder.rglob("*.*")):
        held.update(file.relative_to(folder).as_posix().encode() + file.read_bytes())
    stored = KEPT / f"{held.hexdigest()[:24]}.npy"
    if not stored.exists():
        KEPT.mkdir(parents=True, exist_ok=True)
        numpy.save(stored, lit(size, lambda: photographed(folder, size), view).astype(numpy.float16))
    return numpy.load(stored).astype(numpy.float32)


def written(name, *cells):
    values = numpy.concatenate(cells, 1)
    image = bpy.data.images.new("pair", values.shape[1], values.shape[0])
    image.pixels.foreach_set(values[::-1].ravel())
    image.filepath_raw, image.file_format = str(work / f"{name}.png"), "PNG"
    image.save()
    print("DRAWN", name, flush=True)


def pairs(subject):
    """Ours on the left, the reference on the right, one image a view"""
    name = subject["name"]
    rows = {part: numpy.load(work / f"{name}-{part}.npy") for part in ("whole", "close")}
    reference, sizes = work / f"{name}-reference", {"whole": subject["size"], "close": subject["close"]}
    photograph = next(iter(reference.glob("photograph.*")), None)
    color, roughness, height = flat_maps(rows["whole"])
    theirs = reference_maps(reference / "whole") if (reference / "whole").is_dir() else ()
    written(f"{name}-color", color, *theirs[:1])
    written(f"{name}-roughness-height", roughness, height)
    for part in sizes:
        texels = min((min(loaded(file).shape[:2]) for file in (reference / part).glob("*.*")), default=PIXELS)
        if texels < PIXELS:
            print(f"REFERENCE {name} {part}: {texels} texels for {PIXELS} pixels, blur there is the scan's own", flush=True)

    def seen(view, part):
        if theirs:
            return (compared(reference / part, sizes[part], view),)
        if photograph is None or view == "grazing":
            return ()
        held = loaded(photograph)
        side = min(held.shape[:2])
        return (fitted(held[:side, :side, :3] if view == "arm" else held[side // 4 : side // 2, side // 4 : side // 2, :3]),)

    for view, (part, *_) in VIEWS.items():
        written(f"{name}-{view}", lit(sizes[part], lambda: surface(rows[part]), view), *seen(view, part))


failed = []
for subject in json.loads(Path(sys.argv[-1]).read_text()):
    try:
        pairs(subject)
        print("ENDED", subject["name"], flush=True)
    except Exception as error:
        failed.append(subject["name"])
        print("FAILED", subject["name"], f"{type(error).__name__}: {error}", flush=True)
    for part in ("whole", "close"):
        (work / f"{subject['name']}-{part}.npy").unlink(missing_ok=True)
(work / ".view.png").unlink(missing_ok=True)
if failed:
    raise SystemExit(1)
