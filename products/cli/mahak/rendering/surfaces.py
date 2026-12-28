"""Procedural, print, and mapped surface evaluation, display encoding, and validity checks."""

from collections.abc import Callable, Collection, Iterable, Iterator, Mapping
from functools import cache, partial
import math
from pathlib import Path
from typing import Final

import msgspec
import numpy
from numpy.typing import NDArray

from rasm.mahak.rendering.drawings import MapSetDrawing, Report
from rasm.mahak.rendering.meshes import Box, Extent, GRID_CELLS, specimen_mesh, SurfaceMesh
from rasm.mahak.views.regions import SurfaceRegion
from rasm.mahak.views.shots import Channel, Form
from rasm.materials.baking.positions import UnwrappedMesh
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, srgb_oetf, xyz_to_oklab
from rasm.rasters.files.buffers import reduced
from rasm.records.transactions import unwrap
from rasm.textures.geometry import MeshPlacement, MeshScene, MeshShape, Openness, Rain
from rasm.textures.materials.illumination import LampResponse
from rasm.textures.materials.listing import Plane
from rasm.textures.materials.maps import MaterialMaps, OpenPBR, Window
from rasm.textures.materials.programs import Atlas, Program, Raster, Supply, Tile
from rasm.textures.materials.surfaces import SurfaceLibrary
from rasm.textures.materials.texture_sets import TextureSet

# --- [VALUES] ---------------------------------------------------------------------------

_EVAL_PACE: Final[Mapping[str, float]] = {"share": 1.0}
MAX_TEXELS: Final = 2**23

# --- [TYPES] ----------------------------------------------------------------------------


class Surface(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Evaluated surface backing a rendered region, supporting tiled fine sampling and coarse surroundings."""

    shape: tuple[int, int]
    covered: tuple[float, float]
    response: LampResponse | None = None
    tiled: bool = False
    body: SurfaceMesh | None = None
    back: Callable[[], MaterialMaps] | None = None
    plots: Mapping[Channel, str]
    baked: Callable[[Box, Collection[str]], MaterialMaps]
    coarse: Callable[[tuple[int, int]], MaterialMaps]
    report: Callable[[MaterialMaps, Iterable[Mapping[str, Plane]]], Report] = lambda *_: Report()

    @property
    def extent(self) -> Extent:
        """Physical bounds `((0, width), (0, height))` in meters."""
        return (0.0, self.covered[0]), (0.0, self.covered[1])

    @property
    def samples(self) -> tuple[int, int]:
        """Mesh vertex grid dimensions `(columns, rows)`, capped at twice `GRID_CELLS`."""
        return min(self.shape[0], 2 * GRID_CELLS), min(self.shape[1], 2 * GRID_CELLS)

    def sample_fine(self, cells: Extent, /) -> tuple[MaterialMaps, Extent]:
        """Evaluates full-resolution texels covering `cells` plus a 1-texel border."""
        spans = zip(cells, self.shape, self.covered, strict=True)
        columns, rows = ((max(math.floor(first * count / span) - 1, 0), min(math.ceil(last * count / span) + 1, count), span / count) for (first, last), count, span in spans)
        across, down = ((first * texel, last * texel) for first, last, texel in (columns, rows))
        return self.baked((columns[:2], rows[:2]), ()), (across, down)

    def mesh_relief(self, maps: MaterialMaps, /) -> Plane | None:
        """Downsamples full-resolution height to the vertex grid when `maps` is not already at that resolution."""
        (columns, rows), (wide, high) = self.shape, self.samples
        match maps.extent:
            case (h, w) if (h, w) == (high, wide):
                return None
            case (r, c) if (r, c) == (rows, columns):
                height = maps.outermost
                return None if height.size == 1 else unwrap(reduced(height, (0.0, 0.0, columns, rows), self.samples))
            case _:
                heights = numpy.empty((high, wide, 1), numpy.float32)
                for band in Window.cut((high, wide), (max(1, MAX_TEXELS * high // (rows * columns)), wide)):
                    top, bottom = (edge * rows / high for edge in (band.top, band.top + band.height))
                    first, last = math.floor(top), math.ceil(bottom)
                    held = self.baked(((0, columns), (first, last)), ("coat_height",))
                    height = numpy.broadcast_to(held.outermost, (last - first, columns, 1))
                    heights[band.texels()] = unwrap(reduced(height, (0.0, top - first, columns, bottom - top), (wide, band.height)))
                return heights

    def channel_planes(self) -> dict[Channel, Plane]:
        """Evaluates standalone color, roughness, and height planes for map inspection."""
        columns, rows = self.shape
        maps, lanes = self.baked(((0, columns), (0, rows)), self.plots.values()), {Channel.COLOR: numpy.s_[..., :3]}
        held = {channel: maps.values[name][lanes.get(channel, numpy.s_[..., 0])] for channel, name in self.plots.items()}
        return {channel: numpy.broadcast_to(plane, (rows, columns, *plane.shape[2:])) for channel, plane in held.items()}


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SURFACES]


def procedural_surface(evaluator: SurfaceLibrary | Program, region: SurfaceRegion, /) -> Surface:
    """Builds a `Surface` backed by a native material `Program` or print `SurfaceLibrary`."""
    (x, y), (columns, rows), first = region.origin, region.texels, region.frames[0]
    angle = math.radians(first.slope or 0.0)
    up = 0.0, math.sin(angle), math.cos(angle)
    given = () if first.slope is None else (Supply(numpy.array([[up]], numpy.float32), ("facing",), basis="object"),)

    def make_raster(pitch: float, shape: tuple[int, int], right: float = 0.0, down: float = 0.0, /) -> Raster:
        return unwrap(create_raster(Tile(shape, pitch=pitch, across="clamp", down="clamp", given=given), origin=(x + right, y + down)))

    def sample_coarse(size: tuple[int, int], /) -> MaterialMaps:
        step = columns // size[0]
        if isinstance(evaluator, Program) and (step * size[0], step * size[1]) == region.texels:
            return _apply_normals(unwrap(whole.maps(shading, reduction=step)))
        pitch = max(region.size) / GRID_CELLS
        wide, high = (max(1, round(span / pitch)) for span in region.size)
        return _apply_normals(unwrap(make_raster(pitch, (high, wide)).maps(shading)))

    def measure_motion() -> dict[str, float]:
        def color(pitch: float, side: int, shift: float, /) -> Plane:
            return unwrap(make_raster(pitch, (side, side), shift).maps("color"))["color"][..., :3]

        means = numpy.array([color(0.064 / side, side, 0.0).mean((0, 1)) for side in (256, 64, 16)])
        shifted = [xyz_to_oklab(color(region.pitch, 64, shift * region.pitch / 16.0) @ BT709_RGB_TO_XYZ.T)[..., 0] for shift in range(16)]
        return {"drift": float(numpy.ptp(means, 0).max() / max(float(means.mean()), 1e-4)), "flicker": float(numpy.std(shifted, 0).mean())}

    create_raster = partial(evaluator.raster, pace=_EVAL_PACE) if isinstance(evaluator, Program) else evaluator.raster
    match evaluator, first.form:
        case Program(), Form.OBJECT:
            body, build_face = _build_object_surface(evaluator, region, up)
            whole, rough, back = (
                build_face(0, columns),
                lambda _: _apply_normals(unwrap(build_face(0, GRID_CELLS).maps(shading))),
                lambda: _apply_normals(unwrap(build_face(1, GRID_CELLS).maps(shading))),
            )
        case _:
            body, whole, rough, back = None, make_raster(region.pitch, (rows, columns)), sample_coarse, None
    shading = *OpenPBR.properties(whole.listing), "slope", "coat_slope", "color"
    return Surface(
        body=body,
        response=evaluator.library.native.functions["material_lamp_response"] if isinstance(evaluator, Program) else evaluator.image.shading_lamp_response,
        back=back,
        shape=region.texels,
        covered=region.size,
        plots={Channel.COLOR: "color", Channel.ROUGHNESS: "joined_roughness", Channel.HEIGHT: "coat_height"},
        baked=lambda area, names: unwrap(whole.maps(names, window=_to_texel_window(area))) if names else _apply_normals(unwrap(whole.maps(shading, window=_to_texel_window(area)))),
        coarse=rough,
        report=lambda maps, limits: Report(faults=tuple(_surface_faults(maps, tuple(limits))), motion=measure_motion() if first.is_clip and first.index in {None, 0} else {}),
    )


def mapped_surface(files: Iterable[Path], spans: tuple[float, float, float], /, *, tiled: bool) -> Surface:
    """Builds a `Surface` from staged texture map files and physical spans `(width, height, relief)`."""
    across, down, relief = spans
    read = unwrap(TextureSet.read(files, size=(across, down)).bind(lambda held: held.maps(depth=relief)))
    maps = msgspec.structs.replace(read, limits={name: read.reach(name) for name in read.values}, uv_map=None if tiled else "")
    rows, columns = maps.extent

    def sample_coarse(size: tuple[int, int], /) -> MaterialMaps:
        held = {name: unwrap(reduced(plane, (0.0, 0.0, columns, rows), size)) for name, plane in maps.varying.items()}
        return msgspec.structs.replace(maps, values={**maps.values, **held}, shape=(size[1], size[0]))

    return Surface(
        shape=(columns, rows),
        covered=(across, down),
        tiled=tiled,
        plots={channel: name for channel, name in MapSetDrawing.plots if name in maps.values},
        baked=lambda area, _: maps.window(_to_texel_window(area)),
        coarse=sample_coarse,
    )


def _build_object_surface(program: Program, region: SurfaceRegion, up: tuple[float, float, float], /) -> tuple[SurfaceMesh, Callable[[int, int], Raster]]:
    across = region.size[0]
    body = specimen_mesh(across, region.frames[0].thickness)
    chart = body.write_uv_layer("object", ((0.0, across), (0.0, across)), separate_back=True)
    library = program.library.native.files[0].with_name("rasm-meshes")
    (mesh,) = unwrap(MeshShape.of((UnwrappedMesh.of(body.mesh, chart),), library=library))
    scene = unwrap(MeshScene.of((MeshPlacement(mesh),)))
    rain, radii = unwrap(scene.drainage(Rain(up=up))), program.radii
    x, y = region.origin

    @cache
    def object_fields(face: int, /) -> tuple[Supply, ...]:
        places = unwrap(mesh.atlas((GRID_CELLS, GRID_CELLS), corner=(float(face), 0.0))).texels(scene=scene)
        sky, _ = unwrap(places.openness(Openness(toward=up)))
        water = unwrap(places.water(rain))
        wet = numpy.divide(water.arriving, water.unsheltered, out=numpy.zeros_like(water.arriving), where=water.unsheltered > 0.0)
        return (
            Supply(sky, ("sky", "visibility"), basis="object"),
            Supply(numpy.dstack((unwrap(places.facing(up=up))[..., :3], water.splash)), ("facing", "splash"), basis="object"),
            Supply(numpy.dstack((water.runoff, wet, sky[..., 3])), ("flow", "rain", "dustfall"), basis="object"),
            *(Supply(plane, ("convexity",), radius, basis="object") for radius, plane in zip(radii, unwrap(places.curvature(radii)), strict=True)),
        )

    def build_face(face: int, side: int, /) -> Raster:
        atlas = unwrap(mesh.atlas((side, side), corner=(float(face), 0.0)))
        points, charts = numpy.empty((side, side, 4), numpy.float32), numpy.empty((side, side), numpy.uint32)
        for part in Window.cut(atlas.shape, (GRID_CELLS, side)):
            band = part.texels()
            points[band], _, charts[band] = unwrap(atlas.texels(msgspec.structs.astuple(part)).position_sites())
        return unwrap(program.raster(Atlas(points, charts, atlas.pitch, given=object_fields(face)), origin=(x + 0.5 * across, y + 0.5 * across), pace=_EVAL_PACE))

    return body, build_face


# --- [TEXELS]


def _to_texel_window(area: Box, /) -> Window:
    (left, right), (top, bottom) = area
    return Window(left, top, right - left, bottom - top)


def _apply_normals(maps: MaterialMaps, /) -> MaterialMaps:
    facings = {name: maps[name] for name in ("geometry_normal", "geometry_coat_normal")}
    return msgspec.structs.replace(maps, values={**{name: plane for name, plane in maps.values.items() if name not in {"slope", "coat_slope"}}, **facings})


def encode_channel(channel: Channel, plane: Plane, /) -> NDArray[numpy.uint8]:
    """Encodes a map channel as 8-bit RGB (sRGB color, linear roughness, or percentile-stretched height)."""
    match channel:
        case Channel.COLOR:
            return encode_srgb(plane)
        case Channel.ROUGHNESS:
            shown = plane
        case Channel.HEIGHT:
            low, high = numpy.percentile(plane, (0.5, 99.5))
            shown = (plane - low) / max(float(high - low), 1e-12)
    return numpy.repeat(numpy.rint(255.0 * numpy.clip(shown, 0.0, 1.0)).astype(numpy.uint8)[..., None], 3, -1)


def encode_srgb(light: Plane, /) -> NDArray[numpy.uint8]:
    """Encodes linear Rec.709 light into clipped 8-bit sRGB display codes."""
    return numpy.rint(255.0 * srgb_oetf(numpy.clip(light, 0.0, 1.0))).astype(numpy.uint8)


# --- [VALIDATION]


def _surface_faults(maps: MaterialMaps, limits: tuple[Mapping[str, Plane], ...], /) -> Iterator[str]:
    ranges = {name: (numpy.min([held[name][0] for held in limits], 0), numpy.max([held[name][1] for held in limits], 0)) for name in limits[0]}
    for name, (lows, highs) in ranges.items():
        held, low, high = maps.listing.channels[name], float(lows.min()), float(highs.max())
        least, most = -math.inf if held.least is None else held.least, math.inf if held.most is None else held.most
        if not (math.isfinite(low) and math.isfinite(high)):
            yield f"{name} holds a number the library lost"
        elif not least - 1e-5 <= low <= high <= most + 1e-5:
            yield f"{name} runs from {low:.4g} to {high:.4g}, outside {least:g} to {most:g}"
    least_color, most_color = ranges["color"]
    lobes = {"transmission_color", "subsurface_color", "specular_color", "coat_color", "fuzz_color", "emission_color"}
    shines = any(peak[3] > 0.0 and peak[:3].any() for name, (_, peak) in ranges.items() if name in lobes)
    if least_color[3] == 1.0 and not most_color[:3].any() and not shines:
        yield "returns, passes and emits no light"
