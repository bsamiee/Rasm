"""Surfaces under a window, formed at any place and pitch or held by maps: what they are at some texels, and what drawing finds of them."""

from collections.abc import Callable, Collection, Iterable, Iterator, Mapping
import math
from pathlib import Path
from typing import Self

import msgspec
import numpy
from numpy.typing import NDArray
from scipy.ndimage import map_coordinates

from rasm.mahak.rendering.bodies import Body, Box, CELLS, Extent, solid
from rasm.mahak.rendering.drawings import Report
from rasm.mahak.views import windows
from rasm.mahak.views.shots import Channel, Form
from rasm.materials.baking.positions import UnwrappedMesh
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, srgb_oetf, xyz_to_oklab
from rasm.records.transactions import unwrap
from rasm.textures.geometry import MeshPlacement, MeshScene, MeshShape, Openness, Rain
from rasm.textures.materials.listing import Plane
from rasm.textures.materials.maps import beside, MaterialMaps, OpenPBR, Window
from rasm.textures.materials.programs import Atlas, Program, Raster, Supply, Tile
from rasm.textures.materials.surfaces import SurfaceLibrary
from rasm.textures.materials.texture_sets import TextureSet

# --- [TYPES] ----------------------------------------------------------------------------


class Surface(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """A surface under a window, whatever holds it: the columns and rows of its texels and the meters they cover, past which a `tiled` one starts again.

    - `plots`: Property each map of a study shows
    - `baked`: Properties named, or all a shader reads without a name, over some columns and rows
    - `coarse`: What a shader reads, at one texel a vertex of the body
    - `found`: What makes it void by some of its texels and the limits of all that were drawn, and what moves in it as the camera does
    """

    shape: tuple[int, int]
    covered: tuple[float, float]
    tiled: bool = False
    body: Body | None = None
    back: MaterialMaps | None = None
    plots: Mapping[Channel, str]
    baked: Callable[[Box, Collection[str]], MaterialMaps]
    coarse: Callable[[], MaterialMaps]
    found: Callable[[MaterialMaps, Iterable[Mapping[str, Plane]]], Report] = lambda *_: Report()

    def fine(self, cells: Box, /) -> tuple[MaterialMaps, Extent]:
        """Reads it at its own texels under some cells and one beside them, with the meters those span."""
        spans = zip(cells, self.shape, self.covered, strict=True)
        columns, rows = ((max(first * count // CELLS - 1, 0), min(-(-last * count // CELLS) + 1, count), span / count) for (first, last), count, span in spans)
        across, down = ((first * texel, last * texel) for first, last, texel in (columns, rows))
        return self.baked((columns[:2], rows[:2]), ()), (across, down)

    def rough(self) -> tuple[MaterialMaps, Extent, Plane]:
        """Reads all of it at one texel a vertex, the meters those span, and the height of each vertex."""
        maps = self.coarse()
        if self.body is not None:
            side = maps.extent[0]
            span = self.covered[0] * side * math.ceil(self.shape[0] / CELLS) / self.shape[0]
            samples = numpy.linspace(-0.5, self.covered[0] / span * side - 0.5, CELLS + 1)
            heights = map_coordinates(maps.outermost[..., 0], numpy.meshgrid(samples, samples, indexing="ij"), order=1, mode="nearest")
            return maps, ((0.0, span), (0.0, span)), heights
        wide, high = ((-0.5 * span / CELLS, span + 0.5 * span / CELLS) for span in self.covered)
        return maps, (wide, high), numpy.broadcast_to(maps.outermost[..., 0], (CELLS + 1, CELLS + 1))

    def planes(self) -> dict[Channel, Plane]:
        """Color, roughness and height in meters, as far as it states them."""
        columns, rows = self.shape
        maps, lanes = self.baked(((0, columns), (0, rows)), self.plots.values()), {Channel.COLOR: numpy.s_[..., :3]}
        held = {channel: maps.values[name][lanes.get(channel, numpy.s_[..., 0])] for channel, name in self.plots.items()}
        return {channel: numpy.broadcast_to(plane, (rows, columns, *plane.shape[2:])) for channel, plane in held.items()}


class Inside(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """What light crosses within a body `depth` meters deep, one matter throughout, as a renderer reads no picture in there.

    What it absorbs and scatters is per meter and band: the least any place takes, or what most take where no back
    ends it, and what most turn aside. `dispersion` is the reciprocal of the Abbe number.
    """

    depth: float
    absorbed: tuple[float, float, float]
    scattered: tuple[float, float, float]
    anisotropy: float
    dispersion: float

    @classmethod
    def of(cls, maps: MaterialMaps, stated: float | None, /) -> Self:
        """Reads it from the texels that pass at least half as much light as the clearest, as deep as those say where nothing is `stated`, 0 for a body without an end or a thin wall."""
        passed = maps["transmission_color"][..., 3]
        clear = passed >= 0.5 * passed.max()

        def among(plane: Plane, /) -> Plane:
            extent = numpy.broadcast_shapes(plane.shape[:2], clear.shape)
            return numpy.broadcast_to(plane, (*extent, plane.shape[-1]))[numpy.broadcast_to(clear, extent)]

        body, *lost = crossed(maps)
        taken, turned = (among(plane * (passed.max() > 0.0)) for plane in lost)
        forward, spread, own = (float(numpy.median(among(maps[name]))) for name in ("transmission_scatter_anisotropy", "dispersion", "thickness"))
        depth = stated or own * float((body[..., 0] & (passed > 0.0)).any())
        (red, green, blue), (warm, middle, cold) = numpy.quantile(taken, 0.5 * (depth == 0.0), axis=0).tolist(), numpy.median(turned, 0).tolist()
        return cls(depth=depth, absorbed=(red, green, blue), scattered=(warm, middle, cold), anisotropy=forward, dispersion=spread)

    def under(self, maps: MaterialMaps, /) -> MaterialMaps:
        """Leaves to the face the color its texels take beyond that over the depth, and to those with no body to cross their tint."""
        (body, taken, _), color, none = crossed(maps), maps["transmission_color"], numpy.zeros((1, 1, 3), numpy.float32)
        tint = numpy.where(body, numpy.exp(numpy.minimum(numpy.array(self.absorbed, numpy.float32) - taken, 0.0) * self.depth), color[..., :3])
        held = {"transmission_color": beside(tint, color[..., 3:]), "transmission_depth": none[..., :1], "scattering": none, "dispersion": none[..., :1] + self.dispersion}
        return msgspec.structs.replace(maps, values={**maps.values, **held})


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SURFACES]


def wrapped(former: Program, window: windows.Window, up: tuple[float, float, float], /) -> tuple[Body, Raster, Raster]:
    """Measures both faces of the same mesh. A single drainage crosses its charts and every part of the picture."""
    across, first = window.across[0], window.frames[0]
    body = solid(across, first.thickness or 0.2 * across)
    chart = body.charted("object", ((0.0, across), (0.0, across)), separate=True)
    library = former.library.native.files[0].with_name("rasm-meshes")
    (mesh,) = unwrap(MeshShape.of((UnwrappedMesh.of(body.mesh, chart),), library=library))
    scene = unwrap(MeshScene.of((MeshPlacement(mesh),)))
    rain, radii = unwrap(scene.drainage(Rain(up=up))), former.radii
    x, y = window.origin

    def face(tile: int, size: int, /) -> Raster:
        """Reads positions at every texel and the fields of the object at the spacing of its mesh."""
        corner, cells = (float(tile), 0.0), min(CELLS, size)
        measured = unwrap(mesh.atlas((cells, cells), corner=corner))
        places = measured.texels(scene=scene)
        sky, _ = unwrap(places.openness(Openness(toward=up)))
        water = unwrap(places.water(rain))
        wet = numpy.divide(water.arriving, water.unsheltered, out=numpy.zeros_like(water.arriving), where=water.unsheltered > 0.0)
        bends = unwrap(places.curvature(radii)) if radii else ()
        known = (
            Supply(sky, ("sky", "visibility"), basis="object"),
            Supply(numpy.dstack((unwrap(places.facing(up=up))[..., :3], water.splash)), ("facing", "splash"), basis="object"),
            Supply(numpy.dstack((water.runoff, wet, sky[..., 3])), ("flow", "rain", "dustfall"), basis="object"),
            *(Supply(plane, ("convexity",), radius, basis="object") for radius, plane in zip(radii, bends, strict=True)),
        )
        atlas = measured if size == cells else unwrap(mesh.atlas((size, size), corner=corner))
        points, charts = numpy.empty((size, size, 4), numpy.float32), numpy.empty((size, size), numpy.uint32)
        for part in Window.cut(atlas.shape, (CELLS, size)):
            band = part.texels()
            points[band], _, charts[band] = unwrap(atlas.texels(msgspec.structs.astuple(part)).position_sites())
        domain = Atlas(points, charts, atlas.pitch, given=known)
        return unwrap(former.raster(domain, origin=(x + 0.5 * across, y + 0.5 * across)))

    return body, face(0, window.texels[0]), face(1, min(CELLS, window.texels[0]))


def formed(former: SurfaceLibrary | Program, window: windows.Window, /) -> Surface:
    """Forms a surface at any place and pitch, so an area of it holds the texels the whole would."""
    (x, y), (columns, rows), first = window.origin, window.texels, window.frames[0]
    angle = math.radians(first.slope or 0.0)
    up = 0.0, math.sin(angle), math.cos(angle)
    given = () if first.slope is None else (Supply(numpy.array([[up]], numpy.float32), ("facing",), basis="object"),)

    def raster(pitch: float, shape: tuple[int, int], right: float = 0.0, down: float = 0.0, /) -> Raster:
        return unwrap(former.raster(Tile(shape, pitch=pitch, across="clamp", down="clamp", given=given), origin=(x + right, y + down)))

    def coarse() -> MaterialMaps:
        """Takes texels as wide as the narrower side of a cell, the middle of the first on the first vertex."""
        if body is not None:
            step = math.ceil(columns / CELLS)
            side = columns // step
            return faced(unwrap(whole.maps(shading, window=Window(0, 0, side * step, side * step), reduction=step)))
        pitch = min(window.across) / CELLS
        wide, high = (round(span / pitch) for span in window.across)
        return picked(faced(unwrap(raster(pitch, (high + 1, wide + 1), -0.5 * pitch, -0.5 * pitch).maps(shading))), (high, wide), 0.5)

    def moved() -> dict[str, float]:
        """Measures the mean color of one area between texels of 0.25, 1 and 4 mm, in shares of it, and the lightness of a texel over 16 shifts of a sixteenth of its width."""

        def color(pitch: float, side: int, shift: float, /) -> Plane:
            return unwrap(raster(pitch, (side, side), shift).maps("color"))["color"][..., :3]

        means = numpy.array([color(0.064 / side, side, 0.0).mean((0, 1)) for side in (256, 64, 16)])
        shifted = [xyz_to_oklab(color(window.pitch, 64, shift * window.pitch / 16.0) @ BT709_RGB_TO_XYZ.T)[..., 0] for shift in range(16)]
        return {"drift": float(numpy.ptp(means, 0).max() / max(float(means.mean()), 1e-4)), "flicker": float(numpy.std(shifted, 0).mean())}

    match former, first.form:
        case Program(), Form.OBJECT:
            body, whole, back = wrapped(former, window, up)
        case _:
            body, whole, back = None, raster(window.pitch, (rows, columns)), None
    shading = *OpenPBR.properties(whole.listing), "slope", "coat_slope", "color"
    return Surface(
        body=body,
        back=None if back is None else faced(unwrap(back.maps(shading))),
        shape=window.texels,
        covered=window.across,
        plots={Channel.COLOR: "color", Channel.ROUGHNESS: "joined_roughness", Channel.HEIGHT: "coat_height"},
        baked=lambda area, names: unwrap(whole.maps(names, window=windowed(area))) if names else faced(unwrap(whole.maps(shading, window=windowed(area)))),
        coarse=coarse,
        found=lambda maps, limits: Report(faults=tuple(voids(maps, tuple(limits))), motion=moved() if first.moving and first.index in {None, 0} else {}),
    )


def scanned(files: Iterable[Path], spans: tuple[float, float, float], /, *, tiled: bool) -> Surface:
    """Reads maps by the meters they span across, down and from their lowest height to their highest."""
    across, down, relief = spans
    read = unwrap(TextureSet.read(files, size=(across, down)).bind(lambda held: held.maps(depth=relief)))
    maps = msgspec.structs.replace(read, limits={name: read.reach(name) for name in read.values}, uv_map=None if tiled else "")
    rows, columns = maps.extent
    named = (Channel.COLOR, "base_color"), (Channel.ROUGHNESS, "specular_roughness"), (Channel.HEIGHT, "height")
    return Surface(
        shape=(columns, rows),
        covered=(across, down),
        tiled=tiled,
        plots={channel: name for channel, name in named if name in maps.values},
        baked=lambda area, _: maps.window(windowed(area)),
        coarse=lambda: picked(maps, (rows, columns), 0.0),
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


def thinned(maps: MaterialMaps, /) -> MaterialMaps:
    """Takes a texel here and there, enough to tell what most of a surface is like."""
    step = max(1, 4 * min(maps.extent) // CELLS)
    held = {name: plane[::step, ::step] for name, plane in maps.varying.items()}
    return msgspec.structs.replace(maps, values={**maps.values, **held}, shape=None, pitch=None if maps.pitch is None else step * maps.pitch)


def crossed(maps: MaterialMaps, /) -> tuple[NDArray[numpy.bool], Plane, Plane]:
    """Tells which texels have a body to cross, which a thin wall has not, and what it absorbs and scatters per meter and band."""
    depth = maps["transmission_depth"] * (maps["geometry_thin_walled"] < 0.5)
    lost = numpy.where(depth > 0.0, -numpy.log(numpy.clip(maps["transmission_color"][..., :3], 1e-5, 1.0)) / numpy.maximum(depth, numpy.finfo(numpy.float32).tiny), 0.0)
    return depth > 0.0, lost * (1.0 - maps["scattering"]), lost * maps["scattering"]


def picked(maps: MaterialMaps, counts: tuple[int, int], lead: float, /) -> MaterialMaps:
    """Takes one texel for each vertex over some rows and columns, the corner some texels into the first."""
    under = numpy.ix_(*(numpy.minimum((numpy.arange(CELLS + 1) * count / CELLS + lead).astype(numpy.intp), most - 1) for count, most in zip(counts, maps.extent, strict=True)))
    return msgspec.structs.replace(maps, values={**maps.values, **{name: plane[under] for name, plane in maps.varying.items()}}, shape=(CELLS + 1, CELLS + 1))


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
    """Names impossible readings and a surface that neither returns nor passes nor gives off any light."""
    ranges = {name: (numpy.min([held[name][0] for held in limits], 0), numpy.max([held[name][1] for held in limits], 0)) for name in limits[0]}
    for name, (lows, highs) in ranges.items():
        held, low, high = maps.listing.channels[name], float(lows.min()), float(highs.max())
        least, most = -math.inf if held.least is None else held.least, math.inf if held.most is None else held.most
        if not (math.isfinite(low) and math.isfinite(high) and least - 1e-5 <= low <= high <= most + 1e-5):
            yield f"{name} runs from {low:.4g} to {high:.4g}, outside {least:g} to {most:g}"
    least_color, most_color = ranges["color"]
    lobes = {"transmission_color", "subsurface_color", "specular_color", "coat_color", "fuzz_color", "emission_color"}
    shines = any(peak[3] > 0.0 and peak[:3].any() for name, (_, peak) in ranges.items() if name in lobes)
    if least_color[3] == 1.0 and not most_color[:3].any() and not shines:
        yield "returns, passes and emits no light"
