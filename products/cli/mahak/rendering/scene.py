"""Blender worker script: shades a surface on a mesh and renders lit views and channel maps."""

from collections.abc import Callable, Iterable, Iterator, Mapping
from functools import cache, lru_cache
from itertools import pairwise, starmap
import math
from pathlib import Path
import sys
from time import perf_counter
from typing import Final

import bpy
import msgspec
import numpy

from rasm.datablocks.objects import create_object
from rasm.mahak.rendering.cameras import SceneCamera
from rasm.mahak.rendering.cycles import add_plane, create_scene, render_region, SCENE_NAMESPACE
from rasm.mahak.rendering.drawings import Job, open_surface, peak_memory_gb, Report
from rasm.mahak.rendering.lighting import apply_lighting, locate_region_skies
from rasm.mahak.rendering.meshes import Box, Extent, flat_mesh, GRID_CELLS, specimen_mesh, SurfaceMesh
from rasm.mahak.rendering.surfaces import encode_channel, encode_srgb, mapped_surface, MAX_TEXELS, procedural_surface, Surface
from rasm.mahak.views.frames import Frame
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

_RULING_SPACING: Final = 0.01

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [GEOMETRY]


def _add_backdrop(scene: bpy.types.Scene, span: float, depth: float, /) -> None:
    place = Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Position", socket_type=bpy.types.NodeSocketVector)
    lines = tuple(values.math("LESS_THAN", values.math("PINGPONG", place[axis], 0.5 * _RULING_SPACING), 0.015 * _RULING_SPACING) for axis in ("X", "Y"))
    paper = values.math("SUBTRACT", 1.0, values.math("MAXIMUM", *lines))
    add_plane(scene, "backdrop", 4.0 * span, Expr.of(bpy.types.ShaderNodeBsdfTranslucent, paper)).location = (0.0, 0.0, -depth)


def _needs_dispersion(region: SurfaceRegion, maps: MaterialMaps, medium: Medium, body: SurfaceMesh, /) -> bool:
    def slope_quantile(facing: Plane, /) -> float:
        return float(numpy.quantile(numpy.arctan2(numpy.hypot(facing[..., 0], facing[..., 1]), numpy.abs(facing[..., 2])), 0.9))

    first, index = region.frames[0], float(numpy.median(maps["specular_ior"]))
    if index <= 1.0:
        return False
    camera = SceneCamera.from_frame(first, region)
    lean = math.cos(camera.elevation) / math.sqrt(index**2 - math.cos(camera.elevation) ** 2)
    through = medium.depth * lean * (1.0 + lean**2) / index * abs(math.sin(camera.elevation))
    wedge = max(slope_quantile(maps["geometry_coat_normal"]), slope_quantile(body.normals) if body.bottom is not None else 0.0)
    return medium.dispersion * (index - 1.0) * (through + (first.backdrop or camera.away) * wedge) > region.pitch


# --- [RENDERING]


def _camera_tiles(surface: Surface, body: SurfaceMesh, maps: MaterialMaps, heights: Plane, camera: SceneCamera, /) -> Iterable[tuple[Box, Box]]:
    inside = float(maps["subsurface_radius_scale"][..., :3].max()) * (maps["subsurface_color"][..., 3].max() > 0.0)
    points = body.displaced_points(heights)
    rows, columns = points.shape[:2]
    reach = 2.0 * (float(numpy.ptp(heights)) + inside)
    across, down = (math.ceil(reach * count / span) for count, span in zip((columns - 1, rows - 1), surface.covered, strict=True))
    visible = numpy.ones((rows - 1, columns - 1), numpy.bool) if body.bottom is None else camera.visible_cells(points)
    max_cells = MAX_TEXELS * (rows - 1) * (columns - 1) / math.prod(surface.shape)
    return camera.partition_tiles(visible, points, max_cells, (across, down))


def _shader(
    surface: Surface, body: SurfaceMesh, medium: Medium, maps: MaterialMaps, heights: Plane | None, mark: Callable[[str, Mapping[str, Plane]], None], /
) -> Callable[[Box | None, tuple[Lamp, ...]], None]:
    ground = medium.face(maps)

    @cache
    def sample_back(read: Callable[[], MaterialMaps], /) -> MaterialMaps:
        behind = medium.face(read())
        body.write_face_mask("back", numpy.zeros(1, numpy.bool), back=True)
        mark("building", behind.surveyed.limits)
        return behind

    @lru_cache(maxsize=1)
    def sample_tile(cells: Box, /) -> tuple[MaterialMaps, Extent]:
        area = body.cell_extent(cells)
        held, reach = surface.sample_fine(area)
        mark("forming", held.surveyed.limits)
        body.write_face_mask("near", body.cells_within(area))
        return medium.face(held), reach

    def layer(name: str, sampled: MaterialMaps, extent: Extent, illumination: Illumination, /) -> SurfaceFields:
        chart = f"{name} places"
        body.write_uv_layer(chart, extent)
        return SurfaceFields.from_maps(sampled, name=name, uv_map=chart, illumination=illumination)

    def layers(cells: Box | None, illumination: Illumination, /) -> Iterator[tuple[str, SurfaceFields]]:
        base = layer("ground", ground, surface.extent, illumination)
        if heights is not None:
            chart, _ = uv_frame(base.uv_map)
            relief = image_texture(ImagePlane("mesh height", (heights,)), chart, members={"extension": "EXTEND", "interpolation": "Linear"})
            base = msgspec.structs.replace(base, mesh_height=relief["Red"])
        yield "ground", base
        if cells is not None:
            detail = layer("near", *sample_tile(cells), illumination)
            yield "near", msgspec.structs.replace(detail, mesh_height=value_or(base.mesh_height, base.outermost))
        if surface.back is not None:
            yield "back", layer("back", sample_back(surface.back), surface.extent, illumination)

    @lru_cache(maxsize=1)
    def shade(cells: Box | None, lamps: tuple[Lamp, ...], /) -> None:
        body.mesh.materials.clear()
        bpy.data.orphans_purge(do_recursive=True)
        (_, first), *over = layers(cells, Illumination(lamps, surface.response))
        terms = {**first.outputs(1.0, layers=((shader_attribute(name), fields) for name, fields in over)), "volume": medium.shader()}
        method = "BOTH" if first.bumped or any(fields.bumped for _, fields in over) else "DISPLACEMENT"
        body.mesh.materials.append(unwrap(install_surface(SCENE_NAMESPACE, terms, SCENE_NAMESPACE, method=method)))
        mark("building", {})

    return shade


def _render_views(surface: Surface, region: SurfaceRegion, out: Path, /) -> Report:
    first, scene = region.frames[0], create_scene(SCENE_NAMESPACE)
    events: list[tuple[str, float, float, Mapping[str, Plane]]] = [("", perf_counter(), 0.0, {})]

    def mark(step: str, limits: Mapping[str, Plane], /) -> None:
        events.append((step, perf_counter(), peak_memory_gb(), limits))

    spans, texels, split = (region.size, region.texels, False) if surface.tiled else (surface.covered, surface.shape, math.prod(surface.shape) > MAX_TEXELS)
    grid = min(texels[0], 2 * GRID_CELLS), min(texels[1], 2 * GRID_CELLS)
    maps = surface.coarse(grid) if split else surface.sample_fine(surface.extent)[0]

    def geometry() -> tuple[SurfaceMesh, Medium, Plane | None]:
        if first.form is Form.OBJECT:
            mark("forming", maps.surveyed.limits)
            body = surface.body or specimen_mesh(region.size[0], first.thickness)
            return body, Medium.of(maps, body.depth), None
        heights = None if surface.tiled else surface.mesh_relief(maps, grid)
        mark("forming", maps.surveyed.limits)
        medium = Medium.of(maps, first.thickness)
        margin = 0.0 if first.shot.sheet_repeats else max(0.25 * max(region.size), 4.0 * medium.depth)
        return flat_mesh(region.size, spans, grid, margin, medium.depth), medium, heights

    body, crossed, heights = geometry()
    medium = crossed if not crossed.dispersion or _needs_dispersion(region, maps, crossed, body) else msgspec.structs.replace(crossed, dispersion=0.0)
    unwrap(create_object(SCENE_NAMESPACE, body.mesh, scene.collection))
    if (coverage := maps.sampled("sheet_coverage")) is not None and coverage.any():
        sheet = unwrap(sheet_mesh(maps, body.points, body.normals, body.quads, body.uv_coords(surface.extent), SCENE_NAMESPACE))
        if sheet is not None:
            unwrap(create_object(SCENE_NAMESPACE, sheet, scene.collection))
    if first.backdrop is not None:
        _add_backdrop(scene, max(region.size), first.backdrop + body.depth)
    shade = _shader(surface, body, medium, maps, heights, mark)

    def expose(camera: SceneCamera, frames: tuple[Frame, ...], /) -> tuple[int, Mapping[str, float]]:
        camera.attach_to(scene)
        canvases = {frame.source: numpy.empty((frame.rows, frame.columns, 3), numpy.uint8) for frame in frames}
        tiles = tuple(_camera_tiles(surface, body, maps, value_or(heights, maps.outermost), camera)) if split else ((((0, camera.size[0]), (0, camera.size[1])), None),)

        def draw(part: Box, cells: Box | None, frame: Frame, /) -> float:
            (left, right), (top, bottom) = part
            shade(cells, apply_lighting(scene, frame))
            light, counts = render_region(scene, part)
            canvases[frame.source][top:bottom, left:right] = encode_srgb(light)
            share = float(counts.sum()) / (frame.rows * frame.columns)
            mark("drawing", {})
            return share

        samples = grouped((frame.source, draw(part, cells, frame)) for part, cells in tiles for frame in frames)
        for name, codes in canvases.items():
            unwrap(write_codes(out / f"{name}.png", codes))
        return len(tiles), {name: sum(values) for name, values in samples.items()}

    taken = tuple(frame for frame in region.frames if frame.channel is None)
    scene.render.use_persistent_data = len(taken) > 1
    cameras = grouped((SceneCamera.from_frame(frame, region), frame) for frame in taken)
    exposures = tuple(starmap(expose, cameras.items()))
    timings = grouped((step, end - start) for (_, start, _, _), (step, end, _, _) in pairwise(events))
    stated = "device", "samples", "max_bounces", "adaptive_threshold", "adaptive_min_samples", "use_denoising"
    return msgspec.structs.replace(
        surface.report(maps, (limits for *_, limits in events if limits)),
        pictures={frame.source: frame.size for frame in taken},
        output_transform="sRGB",
        settings={**{name.removeprefix("use_"): f"{scene.path_resolve(f'cycles.{name}')}" for name in stated}, "parts": str(max(count for count, _ in exposures))},
        samples={source: count for _, counts in exposures for source, count in counts.items()},
        seconds={step: sum(durations) for step, durations in timings.items()},
        memory={step: peak for step, _, peak, _ in events if step},
    )


def _render_maps(surface: Surface, region: SurfaceRegion, out: Path, /) -> dict[str, tuple[int, int]]:
    planes = surface.channel_planes()
    for channel, plane in planes.items():
        numpy.save(out / f"{channel}.npy", plane, allow_pickle=False)
    shown = tuple((frame.source, frame.channel) for frame in region.frames if frame.channel in planes)
    for name, channel in shown:
        unwrap(write_codes(out / f"{name}.png", encode_channel(channel, planes[channel])))
    return dict.fromkeys((name for name, _ in shown), surface.shape)


def _render_job(folder: Path, out: Path, /) -> Report:
    bpy.ops.wm.read_factory_settings(use_empty=True)
    (job, maps), built = Job.read(folder), folder.parents[1]
    region = locate_region_skies(job.region, built / "skies")
    match job.maps:
        case None:
            surface = procedural_surface(unwrap(open_surface(built)), region)
        case spans:
            surface = mapped_surface(maps, spans, tiled=region.frames[0].shot.sheet_repeats > 1)
    channels = {frame.channel for frame in region.frames}
    plain = _render_maps(surface, region, out) if region.frames[0].crop or channels != {None} else {}
    report = _render_views(surface, region, out) if None in channels else Report()
    return msgspec.structs.replace(report, pictures={**plain, **report.pictures}, renderer=f"Blender {bpy.app.version_string} {bpy.app.build_hash.decode()} CYCLES")


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


def _run_job(folder: Path, out: Path, /) -> None:
    try:
        report = _render_job(folder, out)
    except RuntimeError as refused:
        report = Report(refused=str(refused).strip() or "refused without a reason")
    (out / "report.json").write_bytes(msgspec.json.encode(report))


_run_job(*map(Path, sys.argv[-2:]))
