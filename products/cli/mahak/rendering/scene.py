"""Draws one window: a surface formed or mapped, laid on a body, in the light and through the camera of each picture. Blender runs it as a script, a job's folder and that of its answer last in its arguments."""

from collections import defaultdict
from collections.abc import Iterable, Mapping
from functools import lru_cache
import math
from pathlib import Path
import sys
from time import perf_counter
from typing import Final

import bpy
import msgspec
import numpy

from rasm.datablocks.objects import create_object
from rasm.mahak.rendering.bodies import Body, Box, CELLS, Extent, sheet, solid
from rasm.mahak.rendering.cameras import Camera
from rasm.mahak.rendering.drawings import Job, most_held, opened, Report
from rasm.mahak.rendering.lighting import lit, located
from rasm.mahak.rendering.stages import NAMESPACE, square, staged, traced
from rasm.mahak.rendering.surfaces import coded, formed, plotted, scanned, Surface, TEXELS
from rasm.mahak.views.regions import SurfaceRegion
from rasm.mahak.views.shots import Form
from rasm.materials.surfaces.fields import Medium, SurfaceFields
from rasm.materials.surfaces.inputs import value_or
from rasm.materials.surfaces.normals import uv_frame
from rasm.materials.surfaces.outputs import install_surface, sheet_mesh
from rasm.materials.texture_maps.sampling import image_texture, ImagePlane
from rasm.nodes.expressions import values
from rasm.nodes.expressions.values import Expr
from rasm.nodes.geometry.fields import shader_attribute
from rasm.rasters.files.images import write_codes
from rasm.records.iterables import grouped
from rasm.records.transactions import unwrap
from rasm.textures.materials.illumination import Illumination, Lamp
from rasm.textures.materials.listing import Plane
from rasm.textures.materials.maps import MaterialMaps

# --- [VALUES] ---------------------------------------------------------------------------

RULING: Final = 0.01

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [BODIES]


def laid(surface: Surface, window: SurfaceRegion, maps: MaterialMaps, /) -> tuple[Body, Medium]:
    """Lays a window on the object its pictures show, or on a panel that goes on past them unless they show the whole of it, and finds what light crosses inside."""
    first, across = window.frames[0], window.size
    whole = surface.body or (solid(across[0], first.thickness) if first.form is Form.OBJECT else None)
    crossed = Medium.of(maps, first.thickness if whole is None else whole.depth)
    medium = crossed if not crossed.dispersion or fringed(window, maps, crossed, whole) else msgspec.structs.replace(crossed, dispersion=0.0)
    around = 0.0 if first.shot.sheet_repeats else max(0.25 * max(across), 4.0 * medium.depth)
    samples = (min(window.texels[0], 2 * CELLS), min(window.texels[1], 2 * CELLS)) if surface.tiled else surface.samples
    return whole or sheet(across, across if surface.tiled else surface.covered, samples, around, medium.depth), medium


def ruled(scene: bpy.types.Scene, span: float, depth: float, /) -> None:
    """Hangs a sheet ruled every centimeter behind a surface, which passes light."""
    place = Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Position", socket_type=bpy.types.NodeSocketVector)
    lines = tuple(values.math("LESS_THAN", values.math("PINGPONG", place[axis], 0.5 * RULING), 0.015 * RULING) for axis in ("X", "Y"))
    paper = values.math("SUBTRACT", 1.0, values.math("MAXIMUM", *lines))
    square(scene, "backdrop", 4.0 * span, Expr.of(bpy.types.ShaderNodeBsdfTranslucent, paper)).location = (0.0, 0.0, -depth)


def fringed(window: SurfaceRegion, maps: MaterialMaps, medium: Medium, body: Body | None, /) -> bool:
    """Estimates whether red and blue part by a pixel across a pane and beyond a tilted face.

    The shift through the pane follows Snell's law. Beyond it, a wedge turns the ray by about the change of
    index times its angle. Take the angle nine tenths of the relief and of a rounded rim stay under, and the
    camera distance for a background without a stated distance.

    Returns:
        Whether to trace it.
    """

    def slant(facing: Plane, /) -> float:
        return float(numpy.quantile(numpy.arctan2(numpy.hypot(facing[..., 0], facing[..., 1]), numpy.abs(facing[..., 2])), 0.9))

    first, index = window.frames[0], float(numpy.median(maps["specular_ior"]))
    if index <= 1.0:
        return False
    camera = Camera.of(first, window)
    lean = math.cos(camera.elevation) / math.sqrt(index**2 - math.cos(camera.elevation) ** 2)
    through = medium.depth * lean * (1.0 + lean**2) / index * abs(math.sin(camera.elevation))
    wedge = max(slant(maps["geometry_coat_normal"]), slant(body.normals) if body is not None else 0.0)
    return medium.dispersion * (index - 1.0) * (through + (first.backdrop or camera.away) * wedge) > window.pitch


# --- [PICTURES]


def dressed(body: Body, medium: Medium, layers: Mapping[str, SurfaceFields], /) -> None:
    """Shades a body by one material around what light crosses inside, each layer over those before it where the body is marked by its name.

    Light leaves a medium only through the material it came in by, so a face with another one would keep it inside.
    """
    (_, first), *over = layers.items()
    terms = {**first.outputs(1.0, layers=((shader_attribute(name), fields) for name, fields in over)), "volume": medium.shader()}
    method = "BOTH" if any(fields.bumped for fields in layers.values()) else "DISPLACEMENT"
    body.mesh.materials.append(unwrap(install_surface(NAMESPACE, terms, NAMESPACE, method=method)))


def layer(body: Body, name: str, maps: MaterialMaps, extent: Extent, illumination: Illumination, /) -> SurfaceFields:
    """Lays maps over their extent in a chart of their own."""
    chart = f"{name} places"
    body.charted(chart, extent)
    return SurfaceFields.from_maps(maps, name=name, uv_map=chart, illumination=illumination)


def divided(surface: Surface, body: Body, maps: MaterialMaps, heights: Plane, camera: Camera, /) -> Iterable[tuple[Box, Box]]:
    """Divides the picture of a camera so that each part has at full texels the cells it sees and those relief and light inside reach over."""
    inside = float(maps["subsurface_radius_scale"][..., :3].max()) * (maps["subsurface_color"][..., 3].max() > 0.0)
    points = body.raised(heights)
    rows, columns = points.shape[:2]
    reach = 2.0 * (float(numpy.ptp(heights)) + inside)
    across, down = (math.ceil(reach * count / span) for count, span in zip((columns - 1, rows - 1), surface.covered, strict=True))
    faced = numpy.ones((rows - 1, columns - 1), numpy.bool) if body.bottom is None else camera.faced(points)
    most = TEXELS * (rows - 1) * (columns - 1) / math.prod(surface.shape)
    return camera.parts(faced, points, most, (across, down))


def pictured(surface: Surface, window: SurfaceRegion, out: Path, /) -> Report:
    """Draws every lit picture of a window. Its parts share the whole relief, each shading at full resolution the area it sees."""
    first, scene = window.frames[0], staged(NAMESPACE)
    spent, memory, marks = defaultdict[str, float](float), dict[str, float](), [perf_counter()]

    def passed(step: str, /) -> None:
        """Counts the seconds since the last step to this one, and the most memory up to here."""
        marks.append(perf_counter())
        spent[step] += marks[-1] - marks[-2]
        memory[step] = most_held()

    split = not surface.tiled and math.prod(surface.shape) > TEXELS
    maps = surface.coarse(surface.samples) if split else surface.fine(surface.extent)[0]
    heights = None if first.form is Form.OBJECT or surface.tiled else surface.relief(maps)
    passed("forming")
    body, medium = laid(surface, window, maps)
    unwrap(create_object(NAMESPACE, body.mesh, scene.collection))
    if (cover := maps.sampled("sheet_coverage")) is not None and cover.any():
        lifted = unwrap(sheet_mesh(maps, body.points, body.normals, body.quads, body.chart(surface.extent), NAMESPACE))
        if lifted is not None:
            unwrap(create_object(NAMESPACE, lifted, scene.collection))
    if first.backdrop is not None:
        ruled(scene, max(window.size), first.backdrop + body.depth)
    ground, limits = medium.face(maps), [maps.surveyed.limits]
    behind = None if surface.back is None else medium.face(surface.back())
    if behind is not None:
        body.marked("back", numpy.zeros(1, numpy.bool), back=True)
        limits.append(behind.surveyed.limits)

    @lru_cache(maxsize=1)
    def near(cells: Box, /) -> tuple[MaterialMaps, Extent]:
        """Forms the texels once for all lights on this part."""
        area = body.extent(cells)
        held, reach = surface.fine(area)
        limits.append(held.surveyed.limits)
        passed("forming")
        body.marked("near", body.reading(area))
        return medium.face(held), reach

    @lru_cache(maxsize=1)
    def shaded(cells: Box | None, lamps: tuple[Lamp, ...], /) -> None:
        """Shades the body for the lights and cells this part sees."""
        body.mesh.materials.clear()
        bpy.data.orphans_purge(do_recursive=True)
        illumination = Illumination(lamps, surface.response)
        base = layer(body, "ground", ground, surface.extent, illumination)
        if heights is not None:
            chart, _ = uv_frame(base.uv_map)
            relief = image_texture(ImagePlane("mesh height", (heights,)), chart, members={"extension": "EXTEND", "interpolation": "Linear"})
            base = msgspec.structs.replace(base, mesh_height=relief["Red"])
        layers = {"ground": base}
        if cells is not None:
            detail = layer(body, "near", *near(cells), illumination)
            layers["near"] = msgspec.structs.replace(detail, mesh_height=value_or(base.mesh_height, base.outermost))
        if behind is not None:
            layers["back"] = layer(body, "back", behind, ((0.0, window.size[0]), (0.0, window.size[1])), illumination)
        dressed(body, medium, layers)
        passed("building")

    taken, parts, samples = tuple(frame for frame in window.frames if frame.channel is None), list[int](), defaultdict[str, float](float)
    scene.render.use_persistent_data = len(taken) > 1
    for camera, frames in grouped((Camera.of(frame, window), frame) for frame in taken).items():
        camera.placed(scene)
        canvases = {frame.source: numpy.empty((frame.rows, frame.columns, 3), numpy.uint8) for frame in frames}
        shares = tuple(divided(surface, body, maps, value_or(heights, maps.outermost), camera)) if split else ((((0, camera.size[0]), (0, camera.size[1])), None),)
        parts.append(len(shares))
        for part, cells in shares:
            (left, right), (top, bottom) = part
            for frame in frames:
                lamps = lit(scene, frame)
                shaded(cells, lamps)
                light, counts = traced(scene, part)
                canvases[frame.source][top:bottom, left:right] = coded(light)
                samples[frame.source] += float(counts.sum()) / (frame.rows * frame.columns)
                passed("drawing")
        for name, codes in canvases.items():
            unwrap(write_codes(out / f"{name}.png", codes))
    stated = "device", "samples", "max_bounces", "adaptive_threshold", "adaptive_min_samples", "use_denoising"
    return msgspec.structs.replace(
        surface.found(maps, limits),
        pictures={frame.source: (frame.columns, frame.rows) for frame in taken},
        output_transform="sRGB",
        settings={**{name.removeprefix("use_"): f"{scene.path_resolve(f'cycles.{name}')}" for name in stated}, "parts": f"{max(parts)}"},
        samples=dict(samples),
        seconds=dict(spent),
        memory=memory,
    )


def mapped(surface: Surface, window: SurfaceRegion, out: Path, /) -> Report:
    """Shows the maps a window asks for as pictures, the plane behind each beside them."""
    planes = surface.planes()
    for channel, plane in planes.items():
        numpy.save(out / f"{channel}.npy", plane, allow_pickle=False)
    shown = tuple((frame.source, frame.channel) for frame in window.frames if frame.channel in planes)
    for name, channel in shown:
        unwrap(write_codes(out / f"{name}.png", plotted(channel, planes[channel])))
    return Report(pictures=dict.fromkeys((name for name, _ in shown), surface.shape))


def drawn(folder: Path, out: Path, /) -> Report:
    """Draws the pictures of a job, with the planes behind its maps and crops beside them."""
    bpy.ops.wm.read_factory_settings(use_empty=True)
    (job, maps), built = Job.read(folder), folder.parents[1]
    window = located(job.window, built / "skies")
    match job.maps:
        case None:
            surface = formed(unwrap(opened(built)), window)
        case spans:
            surface = scanned(maps, spans, tiled=window.frames[0].shot.sheet_repeats > 1)
    channels = {frame.channel for frame in window.frames}
    plain = mapped(surface, window, out) if window.frames[0].crop or channels != {None} else Report()
    report = pictured(surface, window, out) if None in channels else Report()
    return msgspec.structs.replace(report, pictures={**plain.pictures, **report.pictures}, renderer=f"Blender {bpy.app.version_string} {bpy.app.build_hash.decode()} CYCLES")


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


def entered(folder: Path, out: Path, /) -> None:
    """Writes the report of a job beside its pictures, or what Blender or a library refused."""
    try:
        report = drawn(folder, out)
    except RuntimeError as refused:
        report = Report(refused=str(refused).strip() or "refused without a reason")
    (out / "report.json").write_bytes(msgspec.json.encode(report))


entered(*map(Path, sys.argv[-2:]))
