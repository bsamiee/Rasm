"""Draws one window: a surface formed or mapped, laid on a body, in the light and through the camera of each picture. Blender runs it as a script, a job's folder and that of its answer last in its arguments."""

from collections.abc import Callable, Iterable
from functools import partial
import math
from pathlib import Path
import sys
from typing import Final

import bpy
import msgspec
import numpy

from rasm.datablocks.objects import create_object
from rasm.mahak.rendering.bodies import Body, Box, CELLS, Extent, sheet, slab, Slot, solid
from rasm.mahak.rendering.cameras import Camera
from rasm.mahak.rendering.drawings import Job, Report
from rasm.mahak.rendering.lighting import lit, located
from rasm.mahak.rendering.plate import Evaluator
from rasm.mahak.rendering.stages import NAMESPACE, square, staged, traced
from rasm.mahak.rendering.surfaces import formed, plotted, scanned, Surface, Survey, surveyed
from rasm.mahak.views.shots import Form
from rasm.mahak.views.windows import Window
from rasm.materials.surfaces.fields import SurfaceFields
from rasm.materials.surfaces.outputs import install_surface
from rasm.nodes.expressions import values
from rasm.nodes.expressions.values import Expr
from rasm.rasters.files.images import read_codes, write_codes
from rasm.records.faults import present
from rasm.records.iterables import grouped
from rasm.records.transactions import unwrap
from rasm.textures.materials.maps import MaterialMaps
from rasm.textures.materials.surfaces import SurfaceLibrary

# --- [VALUES] ---------------------------------------------------------------------------

TEXELS: Final = 2**23
RULING: Final = 0.01
STATED: Final = ("cycles.device", "cycles.samples", "cycles.use_denoising", "view_settings.exposure", "view_settings.gamma", "view_settings.look", "view_settings.view_transform")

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


# --- [PICTURES]


def dressed(item: bpy.types.Object, body: Body, maps: MaterialMaps, extent: Extent, layer: str, faces: Iterable[Slot], /) -> Survey:
    """Shades some faces of a body with maps over their extent, whose relief moves the mesh and shades what the mesh cannot hold. A back stays flat."""
    body.charted(layer, extent)
    shader = SurfaceFields.from_maps(maps, name=layer, uv_map=layer).outputs(1.0)
    for face in faces:
        relief = None if face is Slot.BACK else shader["displacement"]
        item.material_slots[face].material = unwrap(install_surface(layer, {**shader, "displacement": relief}, NAMESPACE, method="BOTH"))
    return surveyed(maps)


def divided(item: bpy.types.Object, body: Body, surface: Surface, /) -> tuple[tuple[Slot, ...], tuple[Survey, ...], Callable[[Camera], Iterable[tuple[Box, Box]]]]:
    """Lays a surface at one texel a vertex where it holds more texels than fit.

    Returns:
        The faces left for full texels, what was found of the surface, and how the picture of a camera is divided to have them.
    """
    texels, backs = math.prod(surface.shape), tuple(Slot.BACK for _ in body.backs)
    if surface.tiled or texels <= TEXELS:
        return (Slot.FINE, *backs), (), lambda camera: ((((0, camera.size[0]), (0, camera.size[1])), ((0, CELLS), (0, CELLS))),)
    maps, extent, heights = surface.rough()
    survey = dressed(item, body, maps, extent, "rough", (Slot.COARSE, *backs))
    inside = float(maps["subsurface_radius_scale"][..., :3].max()) * (maps["subsurface_color"][..., 3].max() > 0.0)
    across, down = (math.ceil(2.0 * (float(numpy.ptp(heights)) + inside) * CELLS / span) for span in surface.covered)
    level, raised, most = body.points[body.inner], body.raised(heights), TEXELS * CELLS**2 / texels
    return (Slot.FINE,), (survey,), lambda camera: camera.parts(camera.faced(level), raised, most, (across, down))


def pictured(surface: Surface, window: Window, out: Path, /) -> Report:
    """Draws every lit picture of a window through its camera, in parts where the window holds more texels than fit."""
    scene, body, first = staged(NAMESPACE), laid(surface, window), window.frames[0]
    item = unwrap(create_object(NAMESPACE, body.mesh, scene.collection))
    if first.backdrop is not None:
        ruled(scene, max(window.across), first.backdrop + (first.thickness or 0.0))
    faces, found, parted = divided(item, body, surface)
    surveys, counts, taken = [*found], list[int](), tuple(frame for frame in window.frames if frame.channel is None)
    for camera, frames in grouped((Camera.of(frame, window), frame) for frame in taken).items():
        camera.placed(scene)
        scene.render.use_persistent_data = len(frames) > 1
        canvases, parts = {frame.file: numpy.empty((frame.rows, frame.columns, 3), numpy.uint8) for frame in frames}, tuple(parted(camera))
        counts.append(len(parts))
        for part, cells in parts:
            surveys.append(dressed(item, body, *surface.fine(cells), "fine", faces))
            body.slotted(cells)
            (left, right), (top, bottom) = part
            for frame in frames:
                lit(scene, frame)
                file = traced(scene, part)
                canvases[frame.file][top:bottom, left:right] = unwrap(read_codes(file).bind(partial(present, file, "codes of eight bits")))
            item.material_slots[Slot.FINE].material = None
            bpy.data.orphans_purge(do_recursive=True)
        for name, codes in canvases.items():
            unwrap(write_codes(out / name, codes))
    settings = {path.rpartition(".")[2].removeprefix("use_"): str(scene.path_resolve(path)) for path in STATED}
    return msgspec.structs.replace(
        surface.found(tuple(surveys)),
        pictures={frame.file: (frame.columns, frame.rows) for frame in taken},
        output_transform=scene.display_settings.display_device,
        settings={**settings, "parts": str(max(counts))},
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
