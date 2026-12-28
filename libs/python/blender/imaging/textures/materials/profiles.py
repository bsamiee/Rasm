"""Texture files of a surface, packed as another program reads them."""

from collections.abc import Callable, Generator, Mapping
from contextlib import ExitStack
from functools import cached_property, partial
import math
from pathlib import Path
from types import MappingProxyType
from typing import Final

from expression import Ok
from MaterialX.PyMaterialXCore import Document
from MaterialX.PyMaterialXFormat import writeToXmlString
import msgspec
import numpy
import PyOpenColorIO

from rasm.rasters.color.processors import space_processor
from rasm.rasters.files.buffers import applied, Depth
from rasm.rasters.files.formats import Storage
from rasm.rasters.files.images import BandFile
from rasm.records.faults import combined, completed, Fault, Outcome
from rasm.records.files import atomic_write
from rasm.records.progress import portion
from rasm.textures.errors import TextureReason
from rasm.textures.materials.listing import Listing, Plane
from rasm.textures.materials.maps import beside, COVERAGE, HIGHLIGHT, in_bands, MaterialFile, MaterialMaps, OpenPBR, Window
from rasm.textures.materials.texture_sets import BRIGHTNESS, color_config, Lane, LAYOUT, Levels, listed, TextureFile
from rasm.textures.materialx.surfaces import surface_document, SurfaceLane, Texture

# --- [VALUES] ---------------------------------------------------------------------------

_INCH: Final = 0.0254
_CHANNELS: Final[Mapping[int, tuple[str, ...]]] = MappingProxyType({1: ("Y",), 2: ("Y", "A"), 3: ("R", "G", "B"), 4: ("R", "G", "B", "A")})
_SLOPES: Final[Mapping[str, str]] = MappingProxyType({"geometry_normal": "slope", "geometry_coat_normal": "coat_slope"})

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
    """A texture that takes its rows from the top down, each channel between its own levels."""

    file: TextureFile
    levels: tuple[Levels, ...]
    output: BandFile

    def write(self, encode: PyOpenColorIO.CPUProcessor, maps: MaterialMaps, top: int, /) -> Outcome[None]:
        """Packs and writes the rows of a window, `encode` coding color for a display."""
        planes = {name: maps[name] for name in dict.fromkeys(lane.name for lane in self.file.lanes)}
        coded = (levels.coded(planes[lane.name][..., lane.index : lane.index + 1]) for lane, levels in zip(self.file.lanes, self.levels, strict=True))
        pixels = beside(*coded, shape=maps.extent)
        return self.output.write(top, applied(encode, pixels, straight=True) if self.file.color else pixels)


class _Work(msgspec.Struct, frozen=True, eq=False):
    """A surface being packed: its textures, and some texels of every window behind."""

    source: _Source
    brightness: float | None
    encode: PyOpenColorIO.CPUProcessor
    sheets: tuple[_Sheet, ...]
    thin: tuple[MaterialMaps, ...] = ()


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
        return {name: cls(files) for name, files in msgspec.convert(listed(listing).map(lambda found: found.profiles).default_value({}), dict[str, tuple[TextureFile, ...]]).items()}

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

        def carried(scope: ExitStack, source: _Source, encode: PyOpenColorIO.CPUProcessor, /) -> Outcome[_Work]:
            brightness = self._brightness(source.whole)
            return self._sheets(scope, source.whole, brightness, folder, stem).map(lambda sheets: _Work(source, brightness, encode, sheets))

        with ExitStack() as scope:
            opened = combined(_Source.of(surface, texels), space_processor(color_config(), "lin_rec709", "srgb_tx")).bind(partial(carried, scope))
            shape = surface.summary.extent if isinstance(surface, MaterialFile) else surface.extent
            packed = yield from portion(in_bands(shape, opened, self._packed, texels=texels), start=0.0, share=0.99)
            return packed.bind(partial(self._published, folder, stem))

    @property
    def _joins(self) -> bool:
        """Whether one highlight stands for the core and the haze of a surface."""
        return "joined_roughness" in self.properties

    def _brightness(self, whole: MaterialMaps, /) -> float | None:
        """Peak luminance a picture of the light is relative to where no channel holds how bright it is."""
        lanes = {(lane.name, lane.index) for file in self.files for lane in file.lanes}
        return float(whole.reach("emission_color")[1, 3]) if ("emission_color", 0) in lanes and ("emission_color", 3) not in lanes else None

    def _sheets(self, scope: ExitStack, whole: MaterialMaps, brightness: float | None, folder: Path, stem: str, /) -> Outcome[tuple[_Sheet, ...]]:
        """Starts every texture, with what it states of itself as text."""
        density = {} if whole.pitch is None or whole.pitch <= 0.0 else {"XResolution": _INCH / whole.pitch, "YResolution": _INCH / whole.pitch, "ResolutionUnit": "in"}
        shared = {**whole.fields(HIGHLIGHT if self._joins else ()), **({} if brightness is None else {BRIGHTNESS: str(brightness)}), **density}

        def sheet(file: TextureFile, /) -> Outcome[_Sheet]:
            ends = zip(file.lanes, file.bounds(whole.listing), strict=True)
            spans = {lane.field: msgspec.json.encode(bounds or whole.reach(lane.name)[:, lane.index].tolist()).decode() for lane, bounds in ends}
            texts, space = {**shared, LAYOUT: msgspec.json.encode(file).decode(), **spans}, "srgb_tx" if file.color else PyOpenColorIO.ROLE_DATA
            opened = BandFile.open(
                scope, folder / _filename(file, stem), whole.extent, _CHANNELS[len(file.lanes)], texts, storage=Storage(depth=Depth[file.depth]), colorspace=space, config=color_config()
            )
            return opened.map(lambda output: _Sheet(file, file.levels(whole.listing, spans), output))

        return completed(map(sheet, self.files))

    def _packed(self, held: _Work, window: Window, /) -> Generator[float, None, Outcome[_Work]]:
        """Writes the rows of a window to every texture, and keeps a few of its texels for the document."""
        (rows, columns), brightness = held.source.whole.extent, held.brightness
        kept = numpy.s_[-window.top % (step := max(1, math.isqrt(rows * columns // 2**20))) :: step, ::step]

        def written(maps: MaterialMaps, /) -> Outcome[_Work]:
            shown = maps if brightness is None else _dimmed(maps, brightness)
            thin = {name: plane if plane.shape[:2] == (1, 1) else plane[kept].copy() for name, plane in shown.values.items()}
            sheets = completed(sheet.write(held.encode, shown, window.top) for sheet in held.sheets)
            return sheets.map(lambda _: msgspec.structs.replace(held, thin=(*held.thin, msgspec.structs.replace(shown, values=thin, shape=None))))

        packed = held.source.read(self.properties, window).bind(written)
        yield 1.0
        return packed

    def _published(self, folder: Path, stem: str, held: _Work, /) -> Outcome[Delivery]:
        """Puts the textures at their paths, then the document that shades with them."""
        whole, stated = held.source.whole, held.source.stated
        channels, parents = whole.listing.channels, whole.listing.subchannels
        document, losses = self._document(_stacked(held.thin), {sheet.file: sheet.levels for sheet in held.sheets}, stem, whole.extent)
        unstated = (name for name in self.properties if not (channels[name].derived or name in stated or parents.get(name, ("",))[0] in stated))
        left = tuple(fault for name in unstated for fault in Fault.of(TextureReason.OMITTED, stem, member=name))
        paths = completed(sheet.output.publish() for sheet in held.sheets)
        return paths.bind(lambda paths: atomic_write(folder / f"{stem}.mtlx", writeToXmlString(document).encode()).map(lambda path: Delivery((*paths, path), (*left, *losses))))

    def _document(self, maps: MaterialMaps, levels: Mapping[TextureFile, tuple[Levels, ...]], stem: str, extent: tuple[int, int], /) -> tuple[Document, tuple[Fault, ...]]:
        """Shades the packed files with OpenPBR from some texels of a surface of `extent` rows and columns, and lists what neither a file nor one value of an input carries."""
        listing, surface = maps.listing, (maps.joined() if self._joins else maps).openpbr()
        farthest = float(surface.terms["subsurface_radius"].max()) if "subsurface_radius" in surface.terms else 1.0
        hazed = self._joins and maps.reach("haze")[1, 3] > 0.0
        losses = list(Fault.of(TextureReason.APPROXIMATED, stem, "One wider highlight stands for the sharp core and the haze around it", member="haze") if hazed else ())

        def metric(name: str, /) -> float:
            """Meters in one unit of a property the listing states in micrometers."""
            return 1e-6 if listing.channels[name].code == "um" else 1.0

        def placed(file: TextureFile, position: int, /) -> SurfaceLane:
            lane, ends = file.lanes[position], levels[file][position]
            scale = 1.0 / farthest if lane.name == "subsurface_radius_scale" else metric(lane.name)
            return SurfaceLane(Texture(_filename(file, stem), len(file.lanes), file.color), position, ends.black * scale, ends.white * scale)

        packed = {lane.whole(listing): placed(file, position) for file in self.files for position, lane in enumerate(file.lanes)}
        fed = {term: (channel.exchange, 3 * index) for channel in listing.properties for index, term in enumerate(channel.inputs)}

        def carried(term: str, plane: Plane, /) -> tuple[float | SurfaceLane, ...]:
            """Finds the lanes of a file that hold a term, or states the one value left of it."""
            name, offset = fed.get(term, (term, 0))
            count = plane.shape[-1]
            found = tuple(packed[at] for index in range(count) if (at := Lane(name, offset + index).whole(listing)) in packed)
            ends = tuple(maps.reach(held)[:, first : first + count] for held, first in ((name, offset),) * (term in fed) + (("conductor", 0),) * (term == "base_color"))
            varies = max(float(numpy.ptp(lanes, axis=0).max()) for lanes in (plane.reshape(-1, count), *ends)) > numpy.finfo(numpy.float32).eps
            if len(found) == count and varies:
                return found
            if varies:
                losses.extend(Fault.of(TextureReason.APPROXIMATED, stem, "Its files hold one value for the whole surface", member=term))
            return tuple((plane.mean(axis=(0, 1), dtype=numpy.float64) * (metric(name) if term in fed else 1.0)).tolist())

        def stretched(prefix: str, axis: Plane, /) -> dict[str, tuple[float, ...]]:
            """States the direction of a brushed or turned highlight as one tangent."""
            x, y = axis.mean(axis=(0, 1), dtype=numpy.float64).tolist()
            strength, angle = math.hypot(x, y), 0.5 * math.atan2(y, x)
            if numpy.ptp(axis, axis=(0, 1)).any():
                losses.extend(Fault.of(TextureReason.APPROXIMATED, stem, "Its files hold one direction for the whole surface", member=f"{prefix}_roughness_anisotropy"))
            tangent = "geometry_tangent" if prefix == "specular" else f"geometry_{prefix}_tangent"
            return {f"{prefix}_roughness_anisotropy": (strength,), tangent: (math.cos(angle), math.sin(angle), 0.0)} if strength > 0.0 else {}

        lobes = ("specular", "geometry_normal"), *((("coat", "geometry_coat_normal"),) if "coat_weight" in surface.terms else ())
        terms = {
            **{term: carried(term, plane) for term, plane in surface.terms.items()},
            **{name: values for lobe, _ in lobes for name, values in stretched(lobe, surface.axes[lobe]).items()},
            **{term: tuple(packed[_SLOPES[term], index] for index in range(3)) for _, term in lobes if (_SLOPES[term], 0) in packed},
        }
        height = next((packed[name, 0] for name in ("coat_height", "height") if (name, 0) in packed), None)
        relief = ("height",) if height is None and maps["height"].shape[:2] != (1, 1) else ()
        losses.extend(fault for name in (*surface.omitted, *relief) for fault in Fault.of(TextureReason.OMITTED, stem, member=name))
        span = None if maps.pitch is None else (maps.pitch * extent[1], maps.pitch * extent[0])
        return surface_document(f"material_{stem}", terms, uv_map=maps.uv_map, size=span, height=height), tuple(losses)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _filename(file: TextureFile, stem: str, /) -> str:
    return f"{stem}_{file.suffix}.png"


def _dimmed(maps: MaterialMaps, brightness: float, /) -> MaterialMaps:
    """States the light of some texels as a color relative to one luminance, for files that have no channel for how bright it is."""
    light, white = maps["emission_color"], numpy.full((1, 1, 1), brightness, numpy.float32)
    ends = beside(numpy.array([[[0.0] * 3], [[1.0] * 3]], numpy.float32), white)[:, 0]
    return msgspec.structs.replace(maps, values={**maps.values, "emission_color": beside(light[..., :3] * light[..., 3:] / (brightness or 1.0), white)}, limits={**maps.limits, "emission_color": ends})


def _stacked(bands: tuple[MaterialMaps, ...], /) -> MaterialMaps:
    """Lays bands of one surface below each other."""
    first = bands[0]
    return msgspec.structs.replace(first, values={name: plane if plane.shape[:2] == (1, 1) else numpy.concatenate([band.values[name] for band in bands]) for name, plane in first.values.items()})


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Delivery", "TextureProfile"]
