"""Blender worker script: shades a surface on a mesh and renders lit views and channel maps."""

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
from rasm.mahak.rendering.cameras import SceneCamera
from rasm.mahak.rendering.cycles import add_plane, create_scene, render_region, SCENE_NAMESPACE
from rasm.mahak.rendering.drawings import Job, open_surface, peak_memory_gb, Report
from rasm.mahak.rendering.lighting import apply_lighting, locate_region_skies
from rasm.mahak.rendering.meshes import Box, Extent, flat_mesh, GRID_CELLS, specimen_mesh, SurfaceMesh
from rasm.mahak.rendering.surfaces import encode_channel, encode_srgb, mapped_surface, MAX_TEXELS, procedural_surface, Surface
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


def _build_mesh(surface: Surface, region: SurfaceRegion, maps: MaterialMaps, /) -> tuple[SurfaceMesh, Medium]:
    first, across = region.frames[0], region.size
    whole = surface.body or (specimen_mesh(across[0], first.thickness) if first.form is Form.OBJECT else None)
    crossed = Medium.of(maps, first.thickness if whole is None else whole.depth)
    medium = crossed if not crossed.dispersion or _needs_dispersion(region, maps, crossed, whole) else msgspec.structs.replace(crossed, dispersion=0.0)
    margin = 0.0 if first.shot.sheet_repeats else max(0.25 * max(across), 4.0 * medium.depth)
    samples = (min(region.texels[0], 2 * GRID_CELLS), min(region.texels[1], 2 * GRID_CELLS)) if surface.tiled else surface.samples
    return whole or flat_mesh(across, across if surface.tiled else surface.covered, samples, margin, medium.depth), medium


def _add_backdrop(scene: bpy.types.Scene, span: float, depth: float, /) -> None:
    place = Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Position", socket_type=bpy.types.NodeSocketVector)
    lines = tuple(values.math("LESS_THAN", values.math("PINGPONG", place[axis], 0.5 * _RULING_SPACING), 0.015 * _RULING_SPACING) for axis in ("X", "Y"))
    paper = values.math("SUBTRACT", 1.0, values.math("MAXIMUM", *lines))
    add_plane(scene, "backdrop", 4.0 * span, Expr.of(bpy.types.ShaderNodeBsdfTranslucent, paper)).location = (0.0, 0.0, -depth)


def _needs_dispersion(region: SurfaceRegion, maps: MaterialMaps, medium: Medium, body: SurfaceMesh | None, /) -> bool:
    def slope_quantile(facing: Plane, /) -> float:
        return float(numpy.quantile(numpy.arctan2(numpy.hypot(facing[..., 0], facing[..., 1]), numpy.abs(facing[..., 2])), 0.9))

    first, index = region.frames[0], float(numpy.median(maps["specular_ior"]))
    if index <= 1.0:
        return False
    camera = SceneCamera.from_frame(first, region)
    lean = math.cos(camera.elevation) / math.sqrt(index**2 - math.cos(camera.elevation) ** 2)
    through = medium.depth * lean * (1.0 + lean**2) / index * abs(math.sin(camera.elevation))
    wedge = max(slope_quantile(maps["geometry_coat_normal"]), slope_quantile(body.normals) if body is not None else 0.0)
    return medium.dispersion * (index - 1.0) * (through + (first.backdrop or camera.away) * wedge) > region.pitch


# --- [RENDERING]


def _apply_material(body: SurfaceMesh, medium: Medium, layers: Mapping[str, SurfaceFields], /) -> None:
    (_, first), *over = layers.items()
    terms = {**first.outputs(1.0, layers=((shader_attribute(name), fields) for name, fields in over)), "volume": medium.shader()}
    method = "BOTH" if any(fields.bumped for fields in layers.values()) else "DISPLACEMENT"
    body.mesh.materials.append(unwrap(install_surface(SCENE_NAMESPACE, terms, SCENE_NAMESPACE, method=method)))


def _surface_layer(body: SurfaceMesh, name: str, maps: MaterialMaps, extent: Extent, illumination: Illumination, /) -> SurfaceFields:
    chart = f"{name} places"
    body.write_uv_layer(chart, extent)
    return SurfaceFields.from_maps(maps, name=name, uv_map=chart, illumination=illumination)


def _camera_tiles(surface: Surface, body: SurfaceMesh, maps: MaterialMaps, heights: Plane, camera: SceneCamera, /) -> Iterable[tuple[Box, Box]]:
    inside = float(maps["subsurface_radius_scale"][..., :3].max()) * (maps["subsurface_color"][..., 3].max() > 0.0)
    points = body.displaced_points(heights)
    rows, columns = points.shape[:2]
    reach = 2.0 * (float(numpy.ptp(heights)) + inside)
    across, down = (math.ceil(reach * count / span) for count, span in zip((columns - 1, rows - 1), surface.covered, strict=True))
    visible = numpy.ones((rows - 1, columns - 1), numpy.bool) if body.bottom is None else camera.visible_cells(points)
    max_cells = MAX_TEXELS * (rows - 1) * (columns - 1) / math.prod(surface.shape)
    return camera.partition_tiles(visible, points, max_cells, (across, down))


def _render_views(surface: Surface, region: SurfaceRegion, out: Path, /) -> Report:
    first, scene = region.frames[0], create_scene(SCENE_NAMESPACE)
    spent, memory, marks = defaultdict[str, float](float), dict[str, float](), [perf_counter()]

    def mark_step(step: str, /) -> None:
        marks.append(perf_counter())
        spent[step] += marks[-1] - marks[-2]
        memory[step] = peak_memory_gb()

    split = not surface.tiled and math.prod(surface.shape) > MAX_TEXELS
    maps = surface.coarse(surface.samples) if split else surface.sample_fine(surface.extent)[0]
    heights = None if first.form is Form.OBJECT or surface.tiled else surface.mesh_relief(maps)
    mark_step("forming")
    body, medium = _build_mesh(surface, region, maps)
    unwrap(create_object(SCENE_NAMESPACE, body.mesh, scene.collection))
    if (
        (cover := maps.sampled("sheet_coverage")) is not None
        and cover.any()
        and (lifted := unwrap(sheet_mesh(maps, body.points, body.normals, body.quads, body.uv_coords(surface.extent), SCENE_NAMESPACE))) is not None
    ):
        unwrap(create_object(SCENE_NAMESPACE, lifted, scene.collection))
    if first.backdrop is not None:
        _add_backdrop(scene, max(region.size), first.backdrop + body.depth)
    ground, limits = medium.face(maps), [maps.surveyed.limits]
    behind = None if surface.back is None else medium.face(surface.back())
    if behind is not None:
        body.write_face_mask("back", numpy.zeros(1, numpy.bool), back=True)
        limits.append(behind.surveyed.limits)

    @lru_cache(maxsize=1)
    def sample_tile(cells: Box, /) -> tuple[MaterialMaps, Extent]:
        area = body.cell_extent(cells)
        held, reach = surface.sample_fine(area)
        limits.append(held.surveyed.limits)
        mark_step("forming")
        body.write_face_mask("near", body.cells_within(area))
        return medium.face(held), reach

    @lru_cache(maxsize=1)
    def shade_tile(cells: Box | None, lamps: tuple[Lamp, ...], /) -> None:
        body.mesh.materials.clear()
        bpy.data.orphans_purge(do_recursive=True)
        illumination = Illumination(lamps, surface.response)
        base = _surface_layer(body, "ground", ground, surface.extent, illumination)
        if heights is not None:
            chart, _ = uv_frame(base.uv_map)
            relief = image_texture(ImagePlane("mesh height", (heights,)), chart, members={"extension": "EXTEND", "interpolation": "Linear"})
            base = msgspec.structs.replace(base, mesh_height=relief["Red"])
        layers = {"ground": base}
        if cells is not None:
            detail = _surface_layer(body, "near", *sample_tile(cells), illumination)
            layers["near"] = msgspec.structs.replace(detail, mesh_height=value_or(base.mesh_height, base.outermost))
        if behind is not None:
            layers["back"] = _surface_layer(body, "back", behind, ((0.0, region.size[0]), (0.0, region.size[1])), illumination)
        _apply_material(body, medium, layers)
        mark_step("building")

    taken, parts, samples = tuple(frame for frame in region.frames if frame.channel is None), list[int](), defaultdict[str, float](float)
    scene.render.use_persistent_data = len(taken) > 1
    for camera, frames in grouped((SceneCamera.from_frame(frame, region), frame) for frame in taken).items():
        camera.attach_to(scene)
        canvases = {frame.source: numpy.empty((frame.rows, frame.columns, 3), numpy.uint8) for frame in frames}
        shares = tuple(_camera_tiles(surface, body, maps, value_or(heights, maps.outermost), camera)) if split else ((((0, camera.size[0]), (0, camera.size[1])), None),)
        parts.append(len(shares))
        for part, cells in shares:
            (left, right), (top, bottom) = part
            for frame in frames:
                lamps = apply_lighting(scene, frame)
                shade_tile(cells, lamps)
                light, counts = render_region(scene, part)
                canvases[frame.source][top:bottom, left:right] = encode_srgb(light)
                samples[frame.source] += float(counts.sum()) / (frame.rows * frame.columns)
                mark_step("drawing")
        for name, codes in canvases.items():
            unwrap(write_codes(out / f"{name}.png", codes))
    stated = "device", "samples", "max_bounces", "adaptive_threshold", "adaptive_min_samples", "use_denoising"
    return msgspec.structs.replace(
        surface.report(maps, limits),
        pictures={frame.source: (frame.columns, frame.rows) for frame in taken},
        output_transform="sRGB",
        settings={**{name.removeprefix("use_"): f"{scene.path_resolve(f'cycles.{name}')}" for name in stated}, "parts": f"{max(parts)}"},
        samples=dict(samples),
        seconds=dict(spent),
        memory=memory,
    )


def _render_maps(surface: Surface, region: SurfaceRegion, out: Path, /) -> Report:
    planes = surface.channel_planes()
    for channel, plane in planes.items():
        numpy.save(out / f"{channel}.npy", plane, allow_pickle=False)
    shown = tuple((frame.source, frame.channel) for frame in region.frames if frame.channel in planes)
    for name, channel in shown:
        unwrap(write_codes(out / f"{name}.png", encode_channel(channel, planes[channel])))
    return Report(pictures=dict.fromkeys((name for name, _ in shown), surface.shape))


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
    plain = _render_maps(surface, region, out) if region.frames[0].crop or channels != {None} else Report()
    report = _render_views(surface, region, out) if None in channels else Report()
    return msgspec.structs.replace(report, pictures={**plain.pictures, **report.pictures}, renderer=f"Blender {bpy.app.version_string} {bpy.app.build_hash.decode()} CYCLES")


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


def _run_job(folder: Path, out: Path, /) -> None:
    try:
        report = _render_job(folder, out)
    except RuntimeError as refused:
        report = Report(refused=str(refused).strip() or "refused without a reason")
    (out / "report.json").write_bytes(msgspec.json.encode(report))


_run_job(*map(Path, sys.argv[-2:]))
