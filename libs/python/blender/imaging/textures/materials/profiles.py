"""Texture files of a surface, packed as another program reads them."""

from collections.abc import Callable, Generator, Mapping
from contextlib import ExitStack
from functools import cached_property
import math
from pathlib import Path
from types import MappingProxyType
from typing import Final

from expression import Error, Ok
from MaterialX.PyMaterialXCore import Document
from MaterialX.PyMaterialXFormat import writeToXmlString
import msgspec
import numpy
import PyOpenColorIO

from rasm.rasters.color.processors import space_processor
from rasm.rasters.files.bands import BandFile
from rasm.rasters.files.buffers import applied, Depth
from rasm.rasters.files.formats import Storage
from rasm.records.faults import combined, completed, Fault, Outcome
from rasm.records.files import atomic_write
from rasm.textures.errors import TextureReason
from rasm.textures.materials.listing import Listing, packaged_listing, Plane
from rasm.textures.materials.maps import COVERAGE, MaterialFile, MaterialMaps, OpenPBR, Window
from rasm.textures.materials.texture_sets import LAYOUT, TextureFile
from rasm.textures.materialx.surfaces import surface_document, SurfaceLane, Texture

# --- [VALUES] ---------------------------------------------------------------------------

_INCH: Final = 0.0254
_CHANNELS: Final[Mapping[int, tuple[str, ...]]] = MappingProxyType({1: ("Y",), 2: ("Y", "A"), 3: ("R", "G", "B"), 4: ("R", "G", "B", "A")})
_HELD: Final = frozenset({"haze", "haze_roughness", "haze_anisotropy", "haze_within", "slope_variance", "slope_covariance", "specular_roughness"})
"""What a roughness that stands for both highlights holds already."""
_SLOPES: Final[Mapping[str, str]] = MappingProxyType({"geometry_normal": "slope", "geometry_coat_normal": "coat_slope"})
_PROJECTED: Final[Mapping[str, tuple[str, int]]] = MappingProxyType({
    "base_color": ("color", 0),
    "base_metalness": ("conductor", 3),
    "coat_roughness": ("coat_resolved_roughness", 0),
    "geometry_opacity": ("color", 3),
    "specular_roughness": ("joined_roughness", 0),
})
"""Derived property and lane that hold a term as another program shades it."""

# --- [TYPES] ----------------------------------------------------------------------------


class _Source(msgspec.Struct, frozen=True, eq=False):
    """A surface to pack: the limits and uniform properties of the whole, the names it states, and its texels window by window."""

    whole: MaterialMaps
    stated: frozenset[str]
    fetch: Callable[[tuple[str, ...], Window], Outcome[MaterialMaps]]

    @classmethod
    def of(cls, surface: MaterialMaps | MaterialFile, texels: int, /) -> Outcome["_Source"]:
        """Opens maps in memory or in a file."""
        match surface:
            case MaterialFile():
                return surface.surveyed(texels=texels).map(lambda file: cls(file.summary, frozenset((*file.layers, *file.summary.values)), lambda names, window: file.maps(names, window=window)))
            case maps:
                whole = msgspec.structs.replace(maps, shape=maps.extent, limits={name: maps.reach(name) for name in maps.values})
                return Ok(cls(whole, frozenset(maps.values), lambda _, window: Ok(whole.window(window))))

    def read(self, wanted: tuple[str, ...], window: Window, /) -> Outcome[MaterialMaps]:
        """Reads a window with what some properties follow from. Normals that heights alone tell take one row more on each side, so no window has an edge in them."""
        names = (*OpenPBR.properties(self.whole.listing), *wanted, *(slope for name, slope in _SLOPES.items() if name in wanted))
        relief = ("height", "coat_height", COVERAGE)
        told = tuple(name for name, slope in _SLOPES.items() if name in wanted and not self.stated & {name, slope} and self.stated & {"height", "coat_height"})
        (rows, columns), wraps = self.whole.extent, self.whole.uv_map is None and self.whole.repeats[0]
        beyond = tuple(row for row in (window.top - 1, window.top + window.height) if told and (wraps or 0 <= row < rows))

        def turned(maps: MaterialMaps, edges: tuple[MaterialMaps, ...], /) -> MaterialMaps:
            above = window.top - 1 in beyond
            bands = tuple(msgspec.structs.replace(band, values={name: plane for name, plane in band.values.items() if name in relief}) for band in (*edges[:above], maps, *edges[above:]))
            grown = msgspec.structs.replace(_stacked(bands), shape=None, repeats=(False, self.whole.repeats[1]))
            normals = {name: plane if (plane := grown[name]).shape[:2] == (1, 1) else plane[above : above + window.height] for name in told}
            return msgspec.structs.replace(maps, values={**maps.values, **normals})

        edges = completed(self.fetch(relief, Window(0, row % rows, columns, 1)) for row in beyond)
        return combined(self.fetch(names, window), edges).map(turned)


class _Sheet(msgspec.Struct, frozen=True, eq=False):
    """A texture that takes its rows from the top down, each channel over the range it is stored in."""

    file: TextureFile
    ranges: tuple[tuple[float, float], ...]
    output: BandFile
    encode: PyOpenColorIO.CPUProcessor | None

    def write(self, maps: MaterialMaps, window: Window, luminance: float | None, /) -> Outcome[None]:
        """Packs the rows of a window, emission over the brightest texel of the surface where no file holds how bright it is."""
        planes = {name: maps[name] for name in dict.fromkeys(lane.name for lane in self.file.lanes)}

        def packed(position: int, /) -> Plane:
            lane, (least, most) = self.file.lanes[position], self.ranges[position]
            plane = planes[lane.name]
            dimmed = plane[..., 3] / (luminance or 1.0) if luminance is not None and lane.name == "emission_color" and lane.index < 3 else 1.0
            held = numpy.clip((plane[..., lane.index] * dimmed - least) / ((most - least) or 1.0), 0.0, 1.0)
            return numpy.broadcast_to(1.0 - held if lane.inverted else held, (window.height, window.width))

        pixels = numpy.stack(tuple(map(packed, range(len(self.ranges)))), axis=-1, dtype=numpy.float32)
        return self.output.write(window.top, pixels if self.encode is None else applied(self.encode, pixels, straight=True))


class Delivery(msgspec.Struct, frozen=True):
    """Files written for another program, and what they could not carry."""

    paths: tuple[Path, ...]
    losses: tuple[Fault, ...] = ()


class TextureProfile(msgspec.Struct, frozen=True, dict=True):
    """Files a program expects of a surface, and what each channel of them holds."""

    files: tuple[TextureFile, ...]

    @cached_property
    def properties(self) -> tuple[str, ...]:
        """Baked properties needed by this layout, in first-use order."""
        return tuple(dict.fromkeys(lane.name for file in self.files for lane in file.lanes))

    @classmethod
    def named(cls, listing: Listing | None = None, /) -> "dict[str, TextureProfile]":
        """Returns the profile of each program and exchange format the listing states, by its name."""
        held = packaged_listing() if listing is None else Ok(listing)
        return {name: cls(files) for name, files in msgspec.convert(held.map(lambda found: found.profiles).default_value({}), dict[str, tuple[TextureFile, ...]]).items()}

    def write(self, surface: MaterialMaps | MaterialFile, folder: Path, stem: str, /, *, texels: int = 2**22) -> Generator[float, None, Outcome[Delivery]]:
        """Writes the textures of a surface, about `texels` texels of it in memory at once, then the MaterialX document that shades with them on its tile or UV layer.

        Every file states its own layout, the range of each channel, where its texels lie and what is the
        same on all of them, so `TextureSet` reads the surface back, and it prints at its real size. A
        property nobody stated is written at the value of an untouched surface. Closing the generator
        leaves every path as it was.

        Returns:
            Files, and as losses what they leave out, unstated properties among them.

        Yields:
            Share done.
        """
        with ExitStack() as scope:
            started = _Source.of(surface, texels).bind(lambda source: self._sheets(scope, source.whole, folder, stem).map(lambda sheets: (source, sheets)))
            if isinstance(started, Error):
                return started
            source, sheets = started.ok
            (rows, columns), luminance = source.whole.extent, self._luminance(source.whole)
            step, thin = max(1, math.isqrt(rows * columns // 2**20)), list[MaterialMaps]()
            for window in Window.cut((rows, columns), (max(1, texels // columns), columns)):
                maps = source.read(self.properties, window).bind(lambda held, window=window: completed(sheet.write(held, window, luminance) for sheet in sheets).map(lambda _: held))
                if isinstance(maps, Error):
                    return maps
                thin.append(_thinned(maps.ok, window, step))
                yield (window.top + window.height) / (rows + 1)
            document, losses = self._document(_stacked(tuple(thin)), stem, (rows, columns))
            whole, channels = source.whole, source.whole.listing.channels
            stated = source.stated | {name for name, (parent, _) in whole.listing.subchannels.items() if parent in source.stated}
            unstated = tuple(fault for name in self.properties if name not in stated and not channels[name].derived for fault in Fault.of(TextureReason.OMITTED, stem, member=name))
            return (
                completed(sheet.output.publish() for sheet in sheets)
                .bind(lambda paths: atomic_write(folder / f"{stem}.mtlx", writeToXmlString(document).encode()).map(lambda path: (*paths, path)))
                .map(lambda paths: Delivery(paths, (*unstated, *losses)))
            )

    @property
    def _joins(self) -> bool:
        """Whether one highlight stands for the core and the haze of a surface."""
        return "joined_roughness" in self.properties

    def _luminance(self, whole: MaterialMaps, /) -> float | None:
        """Peak luminance a color texture is relative to when no channel holds it."""
        lanes = {(lane.name, lane.index) for file in self.files for lane in file.lanes}
        return float(whole.reach("emission_color")[1, 3]) if ("emission_color", 0) in lanes and ("emission_color", 3) not in lanes else None

    def _sheets(self, scope: ExitStack, whole: MaterialMaps, folder: Path, stem: str, /) -> Outcome[tuple[_Sheet, ...]]:
        """Starts every texture, with what it states of itself as text."""
        config = PyOpenColorIO.Config.CreateFromBuiltinConfig("cg-config-latest")
        channels, luminance = whole.listing.channels, self._luminance(whole)
        light = {} if luminance is None else {f"material:{channels['emission_color'].inputs[1]}": str(luminance)}
        density = {} if not whole.pitch else {"XResolution": _INCH / whole.pitch, "YResolution": _INCH / whole.pitch, "ResolutionUnit": "in"}
        shared = {**whole.fields(_HELD if self._joins else ()), **light, **density}

        def sheet(file: TextureFile, encode: PyOpenColorIO.CPUProcessor, /) -> Outcome[_Sheet]:
            ranges = _ranges(file, whole)
            spans = {lane.field: msgspec.json.encode(ends).decode() for lane, ends in zip(file.lanes, ranges, strict=True)}
            texts = {**shared, LAYOUT: msgspec.json.encode(file).decode(), **spans}
            space = "srgb_tx" if file.color else PyOpenColorIO.ROLE_DATA
            opened = BandFile.open(scope, folder / _filename(file, stem), whole.extent, _CHANNELS[len(file.lanes)], texts, storage=Storage(depth=Depth[file.depth]), colorspace=space, config=config)
            return opened.map(lambda output: _Sheet(file, ranges, output, encode if file.color else None))

        return space_processor(config, "lin_rec709", "srgb_tx").bind(lambda encode: completed(sheet(file, encode) for file in self.files))

    def _document(self, maps: MaterialMaps, stem: str, extent: tuple[int, int], /) -> tuple[Document, tuple[Fault, ...]]:
        """Shades the packed files with OpenPBR from some texels of a surface of `extent` rows and columns, and lists what neither a file nor one value of an input carries."""
        surface, luminance = (maps.joined() if self._joins else maps).openpbr(), self._luminance(maps)
        farthest = float(surface.terms["subsurface_radius"].max()) if "subsurface_radius" in surface.terms else 1.0
        hazed = self._joins and maps.reach("haze")[1, 3] > 0.0
        losses = list(Fault.of(TextureReason.APPROXIMATED, stem, "One wider highlight stands for the sharp core and the haze around it", member="haze") if hazed else ())

        def metric(name: str, /) -> float:
            """Meters in one unit of a property the listing states in micrometers."""
            return 1e-6 if maps.listing.channels[name].code == "um" else 1.0

        def placed(file: TextureFile, position: int, /) -> SurfaceLane:
            low, high = _ranges(file, maps)[position]
            lane = file.lanes[position]
            scale = 1.0 / farthest if lane.name == "subsurface_radius_scale" and lane.index < 3 else metric(lane.name)
            ends = (high, low) if lane.inverted else (low, high)
            return SurfaceLane(Texture(_filename(file, stem), len(file.lanes), file.color), position, ends[0] * scale, ends[1] * scale)

        projected = _PROJECTED if self._joins else {**_PROJECTED, "specular_roughness": ("resolved_roughness", 0)}
        packed = {(lane.name, lane.index): placed(file, position) for file in self.files for position, lane in enumerate(file.lanes)}
        fed = {term: (channel.exchange, 3 * index) for channel in maps.listing.properties for index, term in enumerate(channel.inputs)}

        def carried(term: str, plane: Plane, /) -> tuple[float | SurfaceLane, ...]:
            """Finds the lanes of a file that hold a term, or states the one value left of it."""
            sources = tuple(held[term] for held in (projected, fed) if term in held)
            count = plane.shape[-1]
            whole = ((name, offset) for name, offset in sources if all((name, offset + index) in packed for index in range(count)))
            found = next((tuple(packed[name, offset + index] for index in range(count)) for name, offset in whole), None)
            if term == "emission_luminance" and luminance is not None:
                return (luminance,)
            held = (fed[term],) if term in fed else ()
            ends = tuple(maps.reach(name)[:, offset : offset + count] for name, offset in (*held, *((("conductor", 0),) if term == "base_color" else ())))
            varies = max(float(numpy.ptp(lanes, axis=0).max()) for lanes in (plane.reshape(-1, count), *ends)) > numpy.finfo(numpy.float32).eps
            if found is not None and varies:
                return found
            if varies:
                losses.extend(Fault.of(TextureReason.APPROXIMATED, stem, "Its files hold one value for the whole surface", member=term))
            return tuple((plane.mean(axis=(0, 1), dtype=numpy.float64) * (metric(fed[term][0]) if term in fed else 1.0)).tolist())

        def stretched(prefix: str, axis: Plane, /) -> dict[str, tuple[float, ...]]:
            """States the direction of a brushed or turned highlight as one tangent."""
            x, y = axis.mean(axis=(0, 1), dtype=numpy.float64).tolist()
            strength, angle = math.hypot(x, y), 0.5 * math.atan2(y, x)
            if numpy.ptp(axis, axis=(0, 1)).any():
                losses.extend(Fault.of(TextureReason.APPROXIMATED, stem, "Its files hold one direction for the whole surface", member=f"{prefix}_roughness_anisotropy"))
            tangent = "geometry_tangent" if prefix == "specular" else f"geometry_{prefix}_tangent"
            return {f"{prefix}_roughness_anisotropy": (strength,), tangent: (math.cos(angle), math.sin(angle), 0.0)} if strength > 0.0 else {}

        normals = {term: tuple(packed[term, index] for index in range(3)) for term in ("geometry_normal", "geometry_coat_normal") if (term, 0) in packed}
        coated = "coat_weight" in surface.terms
        terms = {
            **{term: carried(term, plane) for term, plane in surface.terms.items()},
            **stretched("specular", surface.axes["specular"]),
            **(stretched("coat", surface.axes["coat"]) if coated else {}),
            **{term: lanes for term, lanes in normals.items() if coated or term == "geometry_normal"},
        }
        height = next((packed[name, 0] for name in ("coat_height", "height") if (name, 0) in packed), None)
        relief = height is None and maps["height"].shape[:2] != (1, 1)
        for name in (*surface.omitted, *(("height",) if relief else ())):
            losses.extend(Fault.of(TextureReason.OMITTED, stem, member=name))
        rows, columns = extent
        span = (maps.pitch * columns, maps.pitch * rows) if maps.pitch is not None else None
        return surface_document(f"material_{stem}", terms, uv_map=maps.uv_map, size=span, height=height), tuple(losses)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _filename(file: TextureFile, stem: str, /) -> str:
    return f"{stem}_{file.suffix}.png"


def _ranges(file: TextureFile, whole: MaterialMaps, /) -> tuple[tuple[float, float], ...]:
    """Values each channel holds at black and white, those the whole surface reaches where the property has no bounds."""

    def ends(position: int, /) -> tuple[float, float]:
        lane = file.lanes[position]
        least, most = lane.bounds(whole.listing.channels[lane.name], color=file.color and position < 3) or whole.reach(lane.name)[:, lane.index].tolist()
        return least, most

    return tuple(map(ends, range(len(file.lanes))))


def _thinned(maps: MaterialMaps, window: Window, step: int, /) -> MaterialMaps:
    """Keeps one texel in `step` of a window each way, counted from the corner of the whole surface."""
    kept = numpy.s_[-window.top % step :: step, ::step]
    return msgspec.structs.replace(maps, values={name: plane if plane.shape[:2] == (1, 1) else plane[kept].copy() for name, plane in maps.values.items()}, shape=None)


def _stacked(bands: tuple[MaterialMaps, ...], /) -> MaterialMaps:
    """Lays bands of one surface below each other."""
    first = bands[0]
    return msgspec.structs.replace(first, values={name: plane if plane.shape[:2] == (1, 1) else numpy.concatenate([band.values[name] for band in bands]) for name, plane in first.values.items()})


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Delivery", "TextureProfile"]
