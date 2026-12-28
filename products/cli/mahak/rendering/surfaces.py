"""Surfaces under a window, formed at any place and pitch or held by maps: what they are at some texels, and what drawing finds of them."""

from collections.abc import Callable, Iterable, Iterator, Mapping
from itertools import batched
import math
from pathlib import Path
from typing import Final

import msgspec
import numpy
from numpy.typing import NDArray

from rasm.mahak.rendering.bodies import Box, CELLS, Extent
from rasm.mahak.rendering.drawings import Report
from rasm.mahak.rendering.plate import Evaluator
from rasm.mahak.views import windows
from rasm.mahak.views.shots import Channel
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, srgb_oetf, xyz_to_oklab
from rasm.records.transactions import unwrap
from rasm.textures.materials.listing import Listing, Plane
from rasm.textures.materials.maps import beside, MaterialMaps, OpenPBR, Window
from rasm.textures.materials.programs import Raster, Tile
from rasm.textures.materials.surfaces import SurfaceLibrary
from rasm.textures.materials.texture_sets import TextureSet

# --- [VALUES] ---------------------------------------------------------------------------

WITHIN: Final = ("transmission_depth", "scattering", "transmission_scatter_anisotropy", "dispersion")

# --- [TYPES] ----------------------------------------------------------------------------

type Survey = tuple[float, Mapping[str, Plane]]


class Surface(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """A surface under a window, whatever holds it.

    - `shape`, `covered`: Columns and rows of its texels, and the meters those span
    - `tiled`: Whether it starts again past them
    - `plots`: Property each map of a study shows
    - `baked`: Holds the properties a shader reads, or those named, over some columns and rows
    - `coarse`: Holds what a shader reads at one texel a vertex of the body
    - `found`: States what makes it void by the texels drawn of it, and what moves in it as the camera does
    """

    shape: tuple[int, int]
    covered: tuple[float, float]
    tiled: bool = False
    plots: Mapping[Channel, str]
    baked: Callable[[Box, Iterable[str] | None], MaterialMaps]
    coarse: Callable[[], MaterialMaps]
    found: Callable[[tuple[Survey, ...]], Report] = lambda _: Report()

    def fine(self, cells: Box, /) -> tuple[MaterialMaps, Extent]:
        """Reads it at its own texels under some cells, with one more on every side for the pixels between two of them, and the meters those span."""
        spans = zip(cells, self.shape, self.covered, strict=True)
        columns, rows = ((max(first * count // CELLS - 1, 0), min(-(-last * count // CELLS) + 1, count), span / count) for (first, last), count, span in spans)
        across, down = ((first * texel, last * texel) for first, last, texel in (columns, rows))
        return self.baked((columns[:2], rows[:2]), None), (across, down)

    def rough(self) -> tuple[MaterialMaps, Extent, Plane]:
        """Reads all of it at one texel a vertex, the meters those span, and the heights a renderer reads at each vertex between the full texels, held a few rows at a time."""
        maps, (columns, rows) = self.coarse(), self.shape

        def stood(count: int, /) -> tuple[NDArray[numpy.intp], Plane]:
            at = numpy.clip(numpy.arange(CELLS + 1) * count / CELLS - 0.5, 0.0, count - 1.0)
            first = numpy.minimum(at.astype(numpy.intp), count - 2)
            return first, (at - first).astype(numpy.float32)

        (left, across), (above, down) = stood(columns), stood(rows)

        def between(held: tuple[int, ...], /) -> Plane:
            low, high = int(above[held[0]]), int(above[held[-1]]) + 2
            plane = numpy.broadcast_to(self.baked(((0, columns), (low, high)), ("height", "coat_height")).outermost[..., 0], (high - low, columns))
            beside = plane[:, left] * (1.0 - across) + plane[:, left + 1] * across
            row, share = above[list(held)] - low, down[list(held), None]
            return numpy.asarray(beside[row] * (1.0 - share) + beside[row + 1] * share, numpy.float32)

        heights = numpy.concatenate(tuple(map(between, batched(range(CELLS + 1), 64))))
        top = heights[..., None]
        raised = {"height": top + maps["height"] - maps["coat_height"], "coat_height": top} if "coat_height" in maps.values else {"height": top}
        wide, high = ((-0.5 * span / CELLS, span + 0.5 * span / CELLS) for span in self.covered)
        return msgspec.structs.replace(maps, values={**maps.values, **raised}), (wide, high), heights

    def planes(self) -> dict[Channel, Plane]:
        """Color, roughness and height in meters over all of it, as far as it states them."""
        columns, rows = self.shape
        maps, lanes = self.baked(((0, columns), (0, rows)), self.plots.values()), {Channel.COLOR: numpy.s_[..., :3]}
        held = {channel: maps.values[name][lanes.get(channel, numpy.s_[..., 0])] for channel, name in self.plots.items()}
        return {channel: numpy.broadcast_to(plane, (rows, columns, *plane.shape[2:])) for channel, plane in held.items()}


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SURFACES]


def formed(former: SurfaceLibrary | Evaluator, window: windows.Window, /) -> Surface:
    """Forms a surface at any place and pitch, so an area of it holds the texels the whole would. A texel of a coarse one is as wide as the narrower side of a cell, the middle of the first on the first vertex."""
    (x, y), (columns, rows), first = window.origin, window.texels, window.frames[0]
    shading = *OpenPBR.properties(former.listing), "slope", "coat_slope", "color"

    def raster(pitch: float, shape: tuple[int, int], right: float = 0.0, down: float = 0.0, /) -> Raster:
        return unwrap(former.raster(Tile(shape, pitch=pitch, across="clamp", down="clamp"), origin=(x + right, y + down)))

    def coarse() -> MaterialMaps:
        pitch = min(window.across) / CELLS
        wide, high = (round(span / pitch) for span in window.across)
        return picked(faced(unwrap(raster(pitch, (high + 1, wide + 1), -0.5 * pitch, -0.5 * pitch).maps(shading))), (high, wide), 0.5)

    def moved() -> dict[str, float]:
        """Measures what a closing camera changes: the mean color of one area between texels of 0.25, 1 and 4 mm, in shares of it, and the lightness of a texel over 16 shifts of a sixteenth of its width."""

        def color(pitch: float, side: int, shift: float, /) -> Plane:
            return unwrap(raster(pitch, (side, side), shift).maps("color"))["color"][..., :3]

        means = numpy.array([color(0.064 / side, side, 0.0).mean((0, 1)) for side in (256, 64, 16)])
        shifted = [xyz_to_oklab(color(window.pitch, 64, shift * window.pitch / 16.0) @ BT709_RGB_TO_XYZ.T)[..., 0] for shift in range(16)]
        return {"drift": float(numpy.ptp(means, 0).max() / max(float(means.mean()), 1e-4)), "flicker": float(numpy.std(shifted, 0).mean())}

    whole = raster(window.pitch, (rows, columns))
    return Surface(
        shape=window.texels,
        covered=window.across,
        plots={Channel.COLOR: "color", Channel.ROUGHNESS: "joined_roughness", Channel.HEIGHT: "coat_height"},
        baked=lambda area, names: unwrap(whole.maps(names, window=windowed(area))) if names else faced(unwrap(whole.maps(shading, window=windowed(area)))),
        coarse=coarse,
        found=lambda surveys: Report(faults=tuple(voids(former.listing, surveys)), motion=moved() if first.moving and first.index in {None, 0} else {}),
    )


def scanned(files: Iterable[Path], spans: tuple[float, float, float], /, *, tiled: bool) -> Surface:
    """Reads maps that span some meters across, down and from their lowest height to their highest, laid side by side where they are `tiled`. A coarse one takes the texel each vertex lies in."""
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
    """States columns and rows as the window of a raster."""
    (left, right), (top, bottom) = area
    return Window(left, top, right - left, bottom - top)


def faced(maps: MaterialMaps, /) -> MaterialMaps:
    """States the way the body and what lies on it face by the slopes they have at each texel, in place of the steps between the heights of two."""
    facings = {name: maps[name] for name in ("geometry_normal", "geometry_coat_normal")}
    return msgspec.structs.replace(maps, values={**{name: plane for name, plane in maps.values.items() if name not in {"slope", "coat_slope"}}, **facings})


def settled(maps: MaterialMaps, /) -> MaterialMaps:
    """States the clean face of the same matter, one texel of it: every property at its median, and what light crosses inside at that of the texels that pass at least half as much as the clearest."""
    thinned = 2 * (slice(None, None, max(1, 4 * min(maps.extent) // CELLS)),)
    color = maps["transmission_color"][thinned]
    clear = color[..., 3] >= 0.5 * color[..., 3].max()

    def middle(plane: Plane, among: NDArray[numpy.bool], /) -> Plane:
        extent = numpy.broadcast_shapes(plane.shape[:2], among.shape)
        return numpy.median(numpy.broadcast_to(plane, (*extent, plane.shape[-1]))[numpy.broadcast_to(among, extent)], 0).astype(numpy.float32)[None, None]

    whole = {name: middle(plane[thinned], numpy.ones((1, 1), numpy.bool)) for name, plane in maps.varying.items()}
    inside = {name: middle(maps[name][thinned], clear) for name in WITHIN}
    crossed = beside(middle(color, clear)[..., :3], middle(color, numpy.ones((1, 1), numpy.bool))[..., 3:])
    return msgspec.structs.replace(maps, values={**maps.values, **whole, **inside, "transmission_color": crossed}, shape=None)


def steeped(maps: MaterialMaps, clean: MaterialMaps, /) -> MaterialMaps:
    """Takes the inside of a body as its clean face states it, as a renderer reads no picture in there. One without depth keeps the tint of each texel."""
    deep, tint = clean["transmission_depth"].max() > 0.0, maps["transmission_color"]
    inside = {**{name: clean[name] for name in WITHIN}, "transmission_color": beside(clean["transmission_color"][..., :3], tint[..., 3:])} if deep else {"dispersion": clean["dispersion"]}
    return msgspec.structs.replace(maps, values={**maps.values, **inside})


def picked(maps: MaterialMaps, counts: tuple[int, int], lead: float, /) -> MaterialMaps:
    """Takes one texel for each vertex of a mesh laid over some rows and columns, its corner some texels into the first."""
    under = numpy.ix_(*(numpy.minimum((numpy.arange(CELLS + 1) * count / CELLS + lead).astype(numpy.intp), most - 1) for count, most in zip(counts, maps.extent, strict=True)))
    return msgspec.structs.replace(maps, values={**maps.values, **{name: plane[under] for name, plane in maps.varying.items()}}, shape=(CELLS + 1, CELLS + 1))


def plotted(channel: Channel, plane: Plane, /) -> NDArray[numpy.uint8]:
    """Shows one plane as a picture: color through the sRGB curve, roughness as it is and height from its lowest to its highest."""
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
    """Codes light in linear Rec.709 for an sRGB display, what is brighter than its white cut off."""
    return numpy.rint(255.0 * srgb_oetf(numpy.clip(light, 0.0, 1.0))).astype(numpy.uint8)


# --- [FAULTS]


def surveyed(maps: MaterialMaps, /) -> Survey:
    """Mean color of some texels, with the least and most of each property they state."""
    return float(maps.values.get("color", maps["base_color"])[..., :3].mean()), {name: maps.reach(name) for name in maps.values}


def voids(listing: Listing, surveys: tuple[Survey, ...], /) -> Iterator[str]:
    """Names what makes a surface void: values that are not finite or leave the limits of their listing, a black surface, or one flat color without relief."""
    reflectance, ranges = surveys[0][0], {name: numpy.stack([reach[name] for _, reach in surveys]) for name in surveys[0][1]}
    for name, reach in ranges.items():
        held, low, high = listing.channels[name], float(reach[:, 0].min()), float(reach[:, 1].max())
        least, most = -math.inf if held.least is None else held.least, math.inf if held.most is None else held.most
        if not least - 1e-5 <= low <= high <= most + 1e-5:
            yield f"{name} runs from {low:.4g} to {high:.4g}, outside {least:g} to {most:g}"
    if reflectance < 0.004 and not any(ranges[name][:, 1, 3].max() > 0.0 for name in ("transmission_color", "subsurface_color")):
        yield f"black, with a mean reflectance of {reflectance:.4f}"
    if all((ranges[name][:, 0].min(0) == ranges[name][:, 1].max(0)).all() for name in ranges.keys() & {"base_color", "conductor", "height", "coat_height"}):
        yield "flat, one color without relief"
