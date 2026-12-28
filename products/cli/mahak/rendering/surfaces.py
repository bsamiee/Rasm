"""Surfaces under a window, formed at any place and pitch or held by maps: what they are at some texels, and what drawing finds of them."""

from collections.abc import Callable, Collection, Iterable, Iterator, Mapping
from functools import cache, partial
import math
from pathlib import Path
from typing import Final

import msgspec
import numpy
from numpy.typing import NDArray

from rasm.mahak.rendering.bodies import Body, Box, CELLS, Extent, solid
from rasm.mahak.rendering.drawings import Report
from rasm.mahak.views import windows
from rasm.mahak.views.shots import Channel, Form
from rasm.materials.baking.positions import UnwrappedMesh
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, srgb_oetf, xyz_to_oklab
from rasm.rasters.files.buffers import reduced
from rasm.records.transactions import unwrap
from rasm.textures.geometry import MeshPlacement, MeshScene, MeshShape, Openness, Rain
from rasm.textures.materials.listing import Plane
from rasm.textures.materials.maps import MaterialMaps, OpenPBR, Window
from rasm.textures.materials.programs import Atlas, Program, Raster, Supply, Tile
from rasm.textures.materials.surfaces import SurfaceLibrary
from rasm.textures.materials.texture_sets import TextureSet

# --- [VALUES] ---------------------------------------------------------------------------

PACE: Final[Mapping[str, float]] = {"share": 1.0}
"""All of the processor, as Blender waits while a surface is formed."""
TEXELS: Final = 2**23
"""Most texels of a surface to form together."""

# --- [TYPES] ----------------------------------------------------------------------------


class Surface(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """A surface under a window, whatever holds it: the columns and rows of its texels and the meters they cover, past which a `tiled` one starts again.

    - `body`, `back`: Object it was measured on, and what a shader reads over its far side
    - `plots`: Property each map of a study shows
    - `baked`: Properties named, or all a shader reads without a name, over some columns and rows
    - `coarse`: What a shader reads beyond the part drawn at full resolution
    - `found`: What makes it void by some of its texels and the limits of all that were drawn, and what moves in it as the camera does
    """

    shape: tuple[int, int]
    covered: tuple[float, float]
    response: Callable[..., object] | None = None
    tiled: bool = False
    body: Body | None = None
    back: Callable[[], MaterialMaps] | None = None
    plots: Mapping[Channel, str]
    baked: Callable[[Box, Collection[str]], MaterialMaps]
    coarse: Callable[[tuple[int, int]], MaterialMaps]
    found: Callable[[MaterialMaps, Iterable[Mapping[str, Plane]]], Report] = lambda *_: Report()

    @property
    def extent(self) -> Extent:
        """Meters covered by the whole surface."""
        return (0.0, self.covered[0]), (0.0, self.covered[1])

    @property
    def samples(self) -> tuple[int, int]:
        """Columns and rows of heights on a sheet, a vertex per texel up to twice the side of the object grid."""
        return min(self.shape[0], 2 * CELLS), min(self.shape[1], 2 * CELLS)

    def fine(self, cells: Extent, /) -> tuple[MaterialMaps, Extent]:
        """Reads it at its own texels under some cells and one beside them, with the meters those span."""
        spans = zip(cells, self.shape, self.covered, strict=True)
        columns, rows = ((max(math.floor(first * count / span) - 1, 0), min(math.ceil(last * count / span) + 1, count), span / count) for (first, last), count, span in spans)
        across, down = ((first * texel, last * texel) for first, last, texel in (columns, rows))
        return self.baked((columns[:2], rows[:2]), ()), (across, down)

    def relief(self, maps: MaterialMaps, /) -> Plane | None:
        """Averages height under each vertex once for all parts, unless the maps already hold those means."""
        (columns, rows), (wide, high) = self.shape, self.samples
        if maps.extent == (high, wide):
            return None
        if maps.extent == (rows, columns):
            height = maps.outermost
            return None if height.size == 1 else unwrap(reduced(height, (0.0, 0.0, columns, rows), self.samples))
        heights = numpy.empty((high, wide, 1), numpy.float32)
        for band in Window.cut((high, wide), (max(1, TEXELS * high // (rows * columns)), wide)):
            top, bottom = (edge * rows / high for edge in (band.top, band.top + band.height))
            first, last = math.floor(top), math.ceil(bottom)
            held = self.baked(((0, columns), (first, last)), ("coat_height",))
            height = numpy.broadcast_to(held.outermost, (last - first, columns, 1))
            heights[band.texels()] = unwrap(reduced(height, (0.0, top - first, columns, bottom - top), (wide, band.height)))
        return heights

    def planes(self) -> dict[Channel, Plane]:
        """Color, roughness and height in meters, as far as it states them."""
        columns, rows = self.shape
        maps, lanes = self.baked(((0, columns), (0, rows)), self.plots.values()), {Channel.COLOR: numpy.s_[..., :3]}
        held = {channel: maps.values[name][lanes.get(channel, numpy.s_[..., 0])] for channel, name in self.plots.items()}
        return {channel: numpy.broadcast_to(plane, (rows, columns, *plane.shape[2:])) for channel, plane in held.items()}


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SURFACES]


def wrapped(former: Program, window: windows.Window, up: tuple[float, float, float], /) -> tuple[Body, Callable[[int, int], Raster]]:
    """Measures both faces of the mesh a window is laid on. A single drainage crosses its charts and every part of the picture.

    Returns:
        The body, and the surface over its front, 0, or its back, 1, by the texels of a side. Each reads what is known of the object at the spacing of its mesh.
    """
    across = window.across[0]
    body = solid(across, window.frames[0].thickness)
    chart = body.charted("object", ((0.0, across), (0.0, across)), separate=True)
    library = former.library.native.files[0].with_name("rasm-meshes")
    (mesh,) = unwrap(MeshShape.of((UnwrappedMesh.of(body.mesh, chart),), library=library))
    scene = unwrap(MeshScene.of((MeshPlacement(mesh),)))
    rain, radii = unwrap(scene.drainage(Rain(up=up))), former.radii
    x, y = window.origin

    @cache
    def known(face: int, /) -> tuple[Supply, ...]:
        places = unwrap(mesh.atlas((CELLS, CELLS), corner=(float(face), 0.0))).texels(scene=scene)
        sky, _ = unwrap(places.openness(Openness(toward=up)))
        water = unwrap(places.water(rain))
        wet = numpy.divide(water.arriving, water.unsheltered, out=numpy.zeros_like(water.arriving), where=water.unsheltered > 0.0)
        return (
            Supply(sky, ("sky", "visibility"), basis="object"),
            Supply(numpy.dstack((unwrap(places.facing(up=up))[..., :3], water.splash)), ("facing", "splash"), basis="object"),
            Supply(numpy.dstack((water.runoff, wet, sky[..., 3])), ("flow", "rain", "dustfall"), basis="object"),
            *(Supply(plane, ("convexity",), radius, basis="object") for radius, plane in zip(radii, unwrap(places.curvature(radii)), strict=True)),
        )

    def raster(face: int, side: int, /) -> Raster:
        atlas = unwrap(mesh.atlas((side, side), corner=(float(face), 0.0)))
        points, charts = numpy.empty((side, side, 4), numpy.float32), numpy.empty((side, side), numpy.uint32)
        for part in Window.cut(atlas.shape, (CELLS, side)):
            band = part.texels()
            points[band], _, charts[band] = unwrap(atlas.texels(msgspec.structs.astuple(part)).position_sites())
        return unwrap(former.raster(Atlas(points, charts, atlas.pitch, given=known(face)), origin=(x + 0.5 * across, y + 0.5 * across), pace=PACE))

    return body, raster


def formed(former: SurfaceLibrary | Program, window: windows.Window, /) -> Surface:
    """Forms a surface at any place and pitch, so an area of it holds the texels the whole would."""
    (x, y), (columns, rows), first = window.origin, window.texels, window.frames[0]
    angle = math.radians(first.slope or 0.0)
    up = 0.0, math.sin(angle), math.cos(angle)
    given = () if first.slope is None else (Supply(numpy.array([[up]], numpy.float32), ("facing",), basis="object"),)

    def raster(pitch: float, shape: tuple[int, int], right: float = 0.0, down: float = 0.0, /) -> Raster:
        return unwrap(laid(Tile(shape, pitch=pitch, across="clamp", down="clamp", given=given), origin=(x + right, y + down)))

    def coarse(size: tuple[int, int], /) -> MaterialMaps:
        """Takes the means of whole squares when the mesh fits them, else forms the surroundings at a coarser pitch."""
        step = columns // size[0]
        if isinstance(former, Program) and (step * size[0], step * size[1]) == window.texels:
            return faced(unwrap(whole.maps(shading, reduction=step)))
        pitch = max(window.across) / CELLS
        wide, high = (max(1, round(span / pitch)) for span in window.across)
        return faced(unwrap(raster(pitch, (high, wide)).maps(shading)))

    def moved() -> dict[str, float]:
        """Measures the mean color of one area between texels of 0.25, 1 and 4 mm, in shares of it, and the lightness of a texel over 16 shifts of a sixteenth of its width."""

        def color(pitch: float, side: int, shift: float, /) -> Plane:
            return unwrap(raster(pitch, (side, side), shift).maps("color"))["color"][..., :3]

        means = numpy.array([color(0.064 / side, side, 0.0).mean((0, 1)) for side in (256, 64, 16)])
        shifted = [xyz_to_oklab(color(window.pitch, 64, shift * window.pitch / 16.0) @ BT709_RGB_TO_XYZ.T)[..., 0] for shift in range(16)]
        return {"drift": float(numpy.ptp(means, 0).max() / max(float(means.mean()), 1e-4)), "flicker": float(numpy.std(shifted, 0).mean())}

    laid = partial(former.raster, pace=PACE) if isinstance(former, Program) else former.raster
    match former, first.form:
        case Program(), Form.OBJECT:
            body, around = wrapped(former, window, up)
            whole, rough, back = around(0, columns), lambda _: faced(unwrap(around(0, CELLS).maps(shading))), lambda: faced(unwrap(around(1, CELLS).maps(shading)))
        case _:
            body, whole, rough, back = None, raster(window.pitch, (rows, columns)), coarse, None
    shading = *OpenPBR.properties(whole.listing), "slope", "coat_slope", "color"
    return Surface(
        body=body,
        response=former.library.native.functions["material_lamp_response"] if isinstance(former, Program) else former.image.shading_lamp_response,
        back=back,
        shape=window.texels,
        covered=window.across,
        plots={Channel.COLOR: "color", Channel.ROUGHNESS: "joined_roughness", Channel.HEIGHT: "coat_height"},
        baked=lambda area, names: unwrap(whole.maps(names, window=windowed(area))) if names else faced(unwrap(whole.maps(shading, window=windowed(area)))),
        coarse=rough,
        found=lambda maps, limits: Report(faults=tuple(voids(maps, tuple(limits))), motion=moved() if first.moving and first.index in {None, 0} else {}),
    )


def scanned(files: Iterable[Path], spans: tuple[float, float, float], /, *, tiled: bool) -> Surface:
    """Reads maps by the meters they span across, down and from their lowest height to their highest."""
    across, down, relief = spans
    read = unwrap(TextureSet.read(files, size=(across, down)).bind(lambda held: held.maps(depth=relief)))
    maps = msgspec.structs.replace(read, limits={name: read.reach(name) for name in read.values}, uv_map=None if tiled else "")
    rows, columns = maps.extent
    named = (Channel.COLOR, "base_color"), (Channel.ROUGHNESS, "specular_roughness"), (Channel.HEIGHT, "height")

    def coarse(size: tuple[int, int], /) -> MaterialMaps:
        held = {name: unwrap(reduced(plane, (0.0, 0.0, columns, rows), size)) for name, plane in maps.varying.items()}
        return msgspec.structs.replace(maps, values={**maps.values, **held}, shape=(size[1], size[0]))

    return Surface(
        shape=(columns, rows),
        covered=(across, down),
        tiled=tiled,
        plots={channel: name for channel, name in named if name in maps.values},
        baked=lambda area, _: maps.window(windowed(area)),
        coarse=coarse,
    )


# --- [TEXELS]


def windowed(area: Box, /) -> Window:
    """States columns and rows as a raster does."""
    (left, right), (top, bottom) = area
    return Window(left, top, right - left, bottom - top)


def faced(maps: MaterialMaps, /) -> MaterialMaps:
    """Faces the body and what lies on it by their slopes at each texel, in place of the steps between two heights."""
    facings = {name: maps[name] for name in ("geometry_normal", "geometry_coat_normal")}
    return msgspec.structs.replace(maps, values={**{name: plane for name, plane in maps.values.items() if name not in {"slope", "coat_slope"}}, **facings})


def plotted(channel: Channel, plane: Plane, /) -> NDArray[numpy.uint8]:
    """Shows color through the sRGB curve, roughness as it is and height from its lowest to its highest."""
    match channel:
        case Channel.COLOR:
            return coded(plane)
        case Channel.ROUGHNESS:
            shown = plane
        case Channel.HEIGHT:
            low, high = numpy.percentile(plane, (0.5, 99.5))
            shown = (plane - low) / max(float(high - low), 1e-12)
    return numpy.repeat(numpy.rint(255.0 * numpy.clip(shown, 0.0, 1.0)).astype(numpy.uint8)[..., None], 3, -1)


def coded(light: Plane, /) -> NDArray[numpy.uint8]:
    """Codes linear Rec.709 for an sRGB display, what is brighter than its white cut off."""
    return numpy.rint(255.0 * srgb_oetf(numpy.clip(light, 0.0, 1.0))).astype(numpy.uint8)


# --- [FAULTS]


def voids(maps: MaterialMaps, limits: tuple[Mapping[str, Plane], ...], /) -> Iterator[str]:
    """Names impossible readings, numbers the library lost, and a surface that neither returns nor passes nor gives off any light."""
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
