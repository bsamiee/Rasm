"""Draws one window: a surface formed or mapped, laid on a body, in the light and through the camera of each picture. Blender runs it as a script, a job's folder and that of its answer last in its arguments."""

from collections import defaultdict
from collections.abc import Generator, Iterable, Mapping
from contextlib import contextmanager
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
from rasm.mahak.rendering.bodies import Body, Box, CELLS, Extent, sheet, slab, solid
from rasm.mahak.rendering.cameras import Camera
from rasm.mahak.rendering.drawings import Job, Report
from rasm.mahak.rendering.lighting import lit, located
from rasm.mahak.rendering.plate import Evaluator
from rasm.mahak.rendering.stages import NAMESPACE, square, staged, traced
from rasm.mahak.rendering.surfaces import coded, formed, Inside, plotted, scanned, settled, Surface, surveyed, thinned
from rasm.mahak.views.shots import Form
from rasm.mahak.views.windows import Window
from rasm.materials.surfaces.fields import SurfaceFields
from rasm.materials.surfaces.outputs import install_surface
from rasm.nodes.expressions import values
from rasm.nodes.expressions.values import Expr
from rasm.nodes.geometry.fields import shader_attribute
from rasm.rasters.files.images import write_codes
from rasm.records.iterables import grouped
from rasm.records.transactions import unwrap
from rasm.textures.materials.listing import Plane
from rasm.textures.materials.maps import MaterialMaps
from rasm.textures.materials.surfaces import SurfaceLibrary

# --- [VALUES] ---------------------------------------------------------------------------

TEXELS: Final = 2**23
RULING: Final = 0.01
STATED: Final = ("cycles.device", "cycles.samples", "cycles.adaptive_threshold", "cycles.adaptive_min_samples", "cycles.use_denoising")

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [BODIES]


def laid(surface: Surface, window: Window, /) -> Body:
    """Lays a window on what its pictures show: an object, or a panel as thick as they state, going on past them unless they show the whole of it."""
    first, across = window.frames[0], window.across
    if first.form is Form.OBJECT:
        return solid(across[0], first.thickness or 0.2 * across[0])
    around = 0.0 if first.shot.whole else max(0.25 * max(across), 4.0 * (first.thickness or 0.0))
    face = sheet(across, across if surface.tiled else surface.covered, around)
    return face if first.thickness is None else slab(face, first.thickness)


def ruled(scene: bpy.types.Scene, span: float, depth: float, /) -> None:
    """Hangs a sheet ruled every centimeter behind a surface, which passes the light from behind it."""
    place = Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Position", socket_type=bpy.types.NodeSocketVector)
    lines = tuple(values.math("LESS_THAN", values.math("PINGPONG", place[axis], 0.5 * RULING), 0.015 * RULING) for axis in ("X", "Y"))
    paper = values.math("SUBTRACT", 1.0, values.math("MAXIMUM", *lines))
    square(scene, "backdrop", 4.0 * span, Expr.of(bpy.types.ShaderNodeBsdfTranslucent, paper)).location = (0.0, 0.0, -depth)


def fringed(window: Window, maps: MaterialMaps, inside: Inside, /) -> bool:
    """Tells whether the red and the blue of a ray part by a pixel on their way through a body to what stands behind it, or as far as the camera is, as in a bead, a wedge or cut glass.

    Every ray carries the color of one wavelength where matter disperses, so where none part it would add their grain
    and nothing else. Nine tenths of a face slant less than what counts as its slant, which leaves out its scratches.

    Returns:
        Whether they part in any picture of the window, always for an object.
    """
    first, facing = window.frames[0], maps["geometry_coat_normal"]
    index, slant = float(numpy.median(maps["specular_ior"])), float(numpy.quantile(numpy.hypot(facing[..., 0], facing[..., 1]) / facing[..., 2], 0.9))

    def shift(camera: Camera, /) -> float:
        lean = math.cos(camera.elevation) / math.sqrt(index**2 - math.cos(camera.elevation) ** 2)
        within, beyond = inside.depth * lean * (1.0 + lean**2) / index, (first.backdrop or camera.away) * slant
        return inside.dispersion * (index - 1.0) * (within + beyond) * camera.size[0] / camera.width

    return first.form is Form.OBJECT or any(shift(Camera.of(frame, window)) > 1.0 for frame in window.frames)


# --- [PICTURES]


@contextmanager
def timed(spent: defaultdict[str, float], step: str, /) -> Generator[None]:
    """Adds the seconds a step takes to those it took before."""
    start = perf_counter()
    try:
        yield
    finally:
        spent[step] += perf_counter() - start


def dressed(body: Body, inside: Inside, layers: Mapping[str, SurfaceFields], /) -> None:
    """Shades a body by one material around what light crosses inside, each layer over those before it where the body is marked by its name.

    Light leaves a medium only through the material it came in by, so a face with another one would keep it inside.
    """
    (_, first), *over = layers.items()
    rates = {"Absorption Coefficients": inside.absorbed, "Scatter Coefficients": inside.scattered, "Anisotropy": inside.anisotropy}
    volume = Expr.of(bpy.types.ShaderNodeVolumeCoefficients, inputs=rates, socket_type=bpy.types.NodeSocketShader) if any((*inside.absorbed, *inside.scattered)) else None
    terms = {**first.outputs(1.0, layers=((shader_attribute(name), fields) for name, fields in over)), "volume": volume}
    method = "BOTH" if any(fields.bumped for fields in layers.values()) else "DISPLACEMENT"
    body.mesh.materials.append(unwrap(install_surface(NAMESPACE, terms, NAMESPACE, method=method)))


def layer(body: Body, name: str, maps: MaterialMaps, extent: Extent, /) -> SurfaceFields:
    """Lays maps over their extent in a chart of their own."""
    chart = f"{name} places"
    body.charted(chart, extent)
    return SurfaceFields.from_maps(maps, name=name, uv_map=chart)


def divided(surface: Surface, body: Body, maps: MaterialMaps, heights: Plane, camera: Camera, /) -> Iterable[tuple[Box, Box]]:
    """Divides the picture of a camera so that each part has its cells at full texels, with those around them that relief and light inside the matter reach over."""
    inside = float(maps["subsurface_radius_scale"][..., :3].max()) * (maps["subsurface_color"][..., 3].max() > 0.0)
    across, down = (math.ceil(2.0 * (float(numpy.ptp(heights)) + inside) * CELLS / span) for span in surface.covered)
    return camera.parts(camera.faced(body.points[body.inner]), body.raised(heights), TEXELS * CELLS**2 / math.prod(surface.shape), (across, down))


def pictured(surface: Surface, window: Window, out: Path, /) -> Report:
    """Draws every lit picture of a window through its camera, in parts where the window holds more texels than fit.

    The ground is the whole surface at its own texels, or at one a vertex where those are too many and each part lays its own over it.

    Returns:
        The pictures it wrote, with what drawing them found and took.
    """
    spent, first, scene, every = defaultdict[str, float](float), window.frames[0], staged(NAMESPACE), ((0, CELLS), (0, CELLS))
    body = laid(surface, window)
    with timed(spent, "forming"):
        maps, extent, *heights = surface.fine(every) if surface.tiled or math.prod(surface.shape) <= TEXELS else surface.rough()
        thin = thinned(maps)
        matter = Inside.of(thin, body.depth)
        inside = msgspec.structs.replace(matter, dispersion=matter.dispersion * fringed(window, thin, matter))
    with timed(spent, "building"):
        unwrap(create_object(NAMESPACE, body.mesh, scene.collection))
        body.marked("back", numpy.zeros(1, numpy.bool), backs=True)
        if first.backdrop is not None:
            ruled(scene, max(window.across), first.backdrop + (first.thickness or 0.0))
        ground = layer(body, "ground", inside.under(maps), extent)
        clean = msgspec.structs.replace(inside, depth=0.0).under(settled(thin))
        back = msgspec.structs.replace(SurfaceFields.from_maps(clean, name="back"), mesh_height=0.0, bumped=False, coat_bumped=False)
    backs, surveys = {"back": back} if body.backs else {}, [surveyed(maps)]

    def near(cells: Box, /) -> SurfaceFields:
        """Lays the surface at its own texels over some cells."""
        with timed(spent, "forming"):
            held, reach = surface.fine(cells)
        surveys.append(surveyed(held))
        with timed(spent, "building"):
            body.marked("near", body.reading(cells))
            return layer(body, "near", inside.under(held), reach)

    @lru_cache(maxsize=1)
    def shaded(cells: Box | None, /) -> None:
        """Shades the body anew for a part that needs other cells at full texels than the last."""
        body.mesh.materials.clear()
        bpy.data.orphans_purge(do_recursive=True)
        over = {} if cells is None else {"near": near(cells)}
        with timed(spent, "building"):
            dressed(body, inside, {"ground": ground, **over, **backs})

    taken, parts, samples = tuple(frame for frame in window.frames if frame.channel is None), list[int](), defaultdict[str, float](float)
    scene.render.use_persistent_data = len(taken) > 1
    for camera, frames in grouped((Camera.of(frame, window), frame) for frame in taken).items():
        camera.placed(scene)
        canvases = {frame.file: numpy.empty((frame.rows, frame.columns, 3), numpy.uint8) for frame in frames}
        shares = tuple(divided(surface, body, maps, heights[0], camera)) if heights else ((((0, camera.size[0]), (0, camera.size[1])), None),)
        parts.append(len(shares))
        for part, cells in shares:
            shaded(cells)
            (left, right), (top, bottom) = part
            for frame in frames:
                with timed(spent, "drawing"):
                    lit(scene, frame)
                    light, counts = traced(scene, part)
                canvases[frame.file][top:bottom, left:right] = coded(light)
                samples[frame.file] += float(counts.sum()) / (frame.rows * frame.columns)
        for name, codes in canvases.items():
            unwrap(write_codes(out / name, codes))
    return msgspec.structs.replace(
        surface.found(tuple(surveys)),
        pictures={frame.file: (frame.columns, frame.rows) for frame in taken},
        output_transform="sRGB",
        settings={**{path.rpartition(".")[2].removeprefix("use_"): f"{scene.path_resolve(path)}" for path in STATED}, "parts": f"{max(parts)}"},
        samples=dict(samples),
        seconds=dict(spent),
    )


def mapped(surface: Surface, window: Window, out: Path, /) -> Report:
    """Shows the maps a window asks for as pictures, and saves the plane behind each beside them."""
    planes = surface.planes()
    for channel, plane in planes.items():
        numpy.save(out / f"{channel}.npy", plane, allow_pickle=False)
    shown = tuple((frame.file, frame.channel) for frame in window.frames if frame.channel in planes)
    for name, channel in shown:
        unwrap(write_codes(out / name, plotted(channel, planes[channel])))
    return Report(pictures=dict.fromkeys((name for name, _ in shown), surface.shape))


def drawn(folder: Path, out: Path, /) -> Report:
    """Draws the pictures of a job, with the planes behind its maps and crops beside them."""
    bpy.ops.wm.read_factory_settings(use_empty=True)
    (job, maps), built = Job.read(folder), folder.parents[1]
    window = located(job.window, built / "skies")
    match job.maps:
        case None:
            surface = formed(unwrap(SurfaceLibrary.open(built)) if (built / "surface.so").is_file() else Evaluator.open(built), window)
        case spans:
            surface = scanned(maps, spans, tiled=window.frames[0].shot.whole > 1)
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
        report = Report(refused=(str(refused).strip() or "refused without a reason",))
    (out / "report.json").write_bytes(msgspec.json.encode(report))


entered(*map(Path, sys.argv[-2:]))
