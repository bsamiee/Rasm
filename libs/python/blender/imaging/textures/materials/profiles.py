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
from rasm.textures.materials.illumination import Illumination
from rasm.textures.materials.listing import listed, Listing, Plane
from rasm.textures.materials.maps import beside, COVERAGE, HIGHLIGHT, in_bands, MaterialFile, MaterialMaps, OpenPBR, Window
from rasm.textures.materials.texture_sets import BRIGHTNESS, color_config, Lane, LAYOUT, Levels, TextureFile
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
                whole = maps.surveyed
                return Ok(cls(whole, frozenset(maps.values), lambda _, window: Ok(whole.window(window))))

    def read(self, wanted: tuple[str, ...], window: Window, /) -> Outcome[MaterialMaps]:
        """Reads some properties over a window. Normals that heights alone tell take one row more on each side, so no window has an edge in them."""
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
        return combined(self.fetch(wanted, window), edges).map(turned)


class _Sheet(msgspec.Struct, frozen=True, eq=False):
    """A texture that takes its rows from the top down, each channel a lane of the surface between levels of its own, a color coded for a display."""

    file: TextureFile
    lanes: tuple[Lane, ...]
    levels: tuple[Levels, ...]
    encode: PyOpenColorIO.CPUProcessor | None
    output: BandFile

    def write(self, maps: MaterialMaps, top: int, /) -> Outcome[None]:
        """Packs and writes the rows of a window."""
        planes = {name: maps[name] for name in dict.fromkeys(lane.name for lane in self.lanes)}
        coded = (levels.coded(planes[lane.name][..., lane.index : lane.index + 1]) for lane, levels in zip(self.lanes, self.levels, strict=True))
        pixels = beside(*coded, shape=maps.extent)
        return self.output.write(top, pixels if self.encode is None else applied(self.encode, pixels, straight=True))


class _Work(msgspec.Struct, frozen=True, eq=False):
    """A surface being packed: its textures, the luminance of a white texel of its light, and some texels of every window behind."""

    source: _Source
    brightness: float | None
    sheets: tuple[_Sheet, ...]
    thin: tuple[MaterialMaps, ...] = ()


class Delivery(msgspec.Struct, frozen=True):
    """Files written for another program, and what they could not carry."""

    paths: tuple[Path, ...]
    losses: tuple[Fault, ...] = ()


class TextureProfile(msgspec.Struct, frozen=True, dict=True):
    """Files a program expects of a surface, and what each channel of them holds.

    `reasons` tells why such files lose a property, by the name designs use, and under a blank name why they lose any other.
    """

    files: tuple[TextureFile, ...]
    reasons: Mapping[str, str] = MappingProxyType({})

    @cached_property
    def properties(self) -> tuple[str, ...]:
        """What the channels of its files hold, in first-use order."""
        return tuple(dict.fromkeys(lane.name for file in self.files for lane in file.lanes))

    def sources(self, listing: Listing, /) -> tuple[str, ...]:
        """Stored properties the files and their document follow from, so one surface formed with those of several profiles serves them all."""
        return tuple(dict.fromkeys((*OpenPBR.properties(listing), *(lane.whole(listing)[0] for file in self.files for lane in file.lanes))))

    @classmethod
    def named(cls, listing: Listing | None = None, /) -> "dict[str, TextureProfile]":
        """Returns the profile of each program and exchange format the listing states, by its name."""

        def stated(held: Listing, /) -> "dict[str, TextureProfile]":
            fates = msgspec.convert(held.deliveries, dict[str, dict[str, object]])
            tables = ({"": (fate["otherwise"],), **msgspec.convert(fate["properties"], dict[str, object])} for fate in (fates.get("open_pbr"), fates.get("textures")) if fate is not None)
            rules = (row for table in tables for row in msgspec.convert(table, dict[str, tuple[dict[str, str], ...]]).items())
            reasons = {name: rule["reason"] for name, given in rules for rule in reversed(given) if "reason" in rule}
            return {name: cls(files, reasons) for name, files in msgspec.convert(held.profiles, dict[str, tuple[TextureFile, ...]]).items()}

        return listed(listing).map(stated).default_value({})

    def write(self, surface: MaterialMaps | MaterialFile, folder: Path, stem: str, /, *, texels: int = 2**22) -> Generator[float, None, Outcome[Delivery]]:
        """Writes the textures of a surface, about `texels` texels of it in memory at once, then the MaterialX document that shades with them on its tile or UV layer.

        Every file states its own layout, the range of each channel, where its texels lie and what is the
        same on all of them, so `TextureSet` reads the surface back, and it prints at its real size. Heights are
        those of the outermost surface, a coat included, unless a file of its own holds the coat. A
        property nobody stated is written at the value of an untouched surface. Closing the generator
        leaves every path as it was.

        Returns:
            Files, and as losses what they leave out, unstated properties among them.

        Yields:
            Share done.
        """
        with ExitStack() as scope:
            opened = combined(_Source.of(surface, texels), space_processor(color_config(), "lin_rec709", "srgb_tx")).bind(partial(self._opened, scope, folder, stem))
            shape = surface.summary.extent if isinstance(surface, MaterialFile) else surface.extent
            packed = yield from portion(in_bands(shape, opened, self._packed, texels=texels), start=0.0, share=0.99)
            return packed.bind(partial(self._published, folder, stem))

    @property
    def _joins(self) -> bool:
        """Whether one highlight stands for the core and the haze of a surface."""
        return "joined_roughness" in self.properties

    def _opened(self, scope: ExitStack, folder: Path, stem: str, source: _Source, encode: PyOpenColorIO.CPUProcessor, /) -> Outcome[_Work]:
        """Starts every texture, with what it states of itself as text. A picture of light that no channel says the brightness of is relative to its peak."""
        whole, lanes = source.whole, {(lane.name, lane.index) for file in self.files for lane in file.lanes}
        brightness = float(whole.reach("emission_color")[1, 3]) if ("emission_color", 0) in lanes and ("emission_color", 3) not in lanes else None
        density = {} if whole.pitch is None or whole.pitch <= 0.0 else {"XResolution": _INCH / whole.pitch, "YResolution": _INCH / whole.pitch, "ResolutionUnit": "in"}
        folded = {"fluorescence", "fluorescence_band"} if "fluorescence" not in self.properties and whole.reach("fluorescence")[1, 3] > 0.0 else set()
        shared = {**whole.fields(folded.union(HIGHLIGHT if self._joins else ())), **({} if brightness is None else {BRIGHTNESS: str(brightness)}), **density}
        outer = {"height": "coat_height"} if "coat_height" in source.stated and "coat_height" not in self.properties else {}

        def sheet(file: TextureFile, /) -> Outcome[_Sheet]:
            held = tuple(msgspec.structs.replace(lane, name=outer.get(lane.name, lane.name)) for lane in file.lanes)
            ends = zip(file.lanes, held, file.bounds(whole.listing), strict=True)
            spans = {lane.field: msgspec.json.encode(bounds or whole.reach(shown.name)[:, shown.index].tolist()).decode() for lane, shown, bounds in ends}
            texts, space = {**shared, LAYOUT: msgspec.json.encode(file).decode(), **spans}, "srgb_tx" if file.color else PyOpenColorIO.ROLE_DATA
            opened = BandFile.open(
                scope, folder / _filename(file, stem), whole.extent, _CHANNELS[len(file.lanes)], texts, storage=Storage(depth=Depth[file.depth]), colorspace=space, config=color_config()
            )
            return opened.map(lambda output: _Sheet(file, held, file.levels(whole.listing, spans), encode if file.color else None, output))

        return completed(map(sheet, self.files)).map(partial(_Work, source, brightness))

    def _packed(self, held: _Work, window: Window, /) -> Generator[float, None, Outcome[_Work]]:
        """Writes the rows of a window to every texture, and keeps a few of its texels for the document."""
        whole, brightness = held.source.whole, held.brightness
        step = max(1, math.isqrt(math.prod(whole.extent) // 2**20))
        kept = numpy.s_[-window.top % step :: step, ::step]

        def written(maps: MaterialMaps, /) -> Outcome[_Work]:
            seen = maps if "fluorescence" in self.properties else _daylit(maps)
            shown = seen if brightness is None else _dimmed(seen, brightness)
            thin = {name: plane if plane.shape[:2] == (1, 1) else plane[kept].copy() for name, plane in shown.values.items()}
            sheets = completed(sheet.write(shown, window.top) for sheet in held.sheets)
            return sheets.map(lambda _: msgspec.structs.replace(held, thin=(*held.thin, msgspec.structs.replace(shown, values=thin, shape=None))))

        packed = held.source.read((*self.sources(whole.listing), *self.properties), window).bind(written)
        yield 1.0
        return packed

    def _published(self, folder: Path, stem: str, held: _Work, /) -> Outcome[Delivery]:
        """Puts the textures at their paths, then the document that shades with them."""
        whole, stated = held.source.whole, held.source.stated
        channels, parents = whole.listing.channels, whole.listing.subchannels
        document, losses = self._document(_stacked(held.thin), held.sheets, stem, whole.extent)
        if whole.reach("fluorescence")[1, 3] > 0.0 and "fluorescence" not in self.properties:
            losses = (*losses, *Fault.of(TextureReason.APPROXIMATED, stem, self.reasons.get("fluorescence"), member="fluorescence"))
        unstated = (name for name in self.properties if not (channels[name].derived or name in stated or parents.get(name, ("",))[0] in stated))
        left = tuple(fault for name in unstated for fault in Fault.of(TextureReason.OMITTED, stem, member=name))
        paths = completed(sheet.output.publish() for sheet in held.sheets)
        return paths.bind(lambda paths: atomic_write(folder / f"{stem}.mtlx", writeToXmlString(document).encode()).map(lambda path: Delivery((*paths, path), (*left, *losses))))

    def _document(self, maps: MaterialMaps, sheets: tuple[_Sheet, ...], stem: str, extent: tuple[int, int], /) -> tuple[Document, tuple[Fault, ...]]:
        """Shades the packed files with OpenPBR from some texels of a surface of `extent` rows and columns, and lists what neither a file nor one value of an input carries."""
        listing, surface = maps.listing, (maps.joined() if self._joins else maps).openpbr()
        farthest = float(surface.terms["subsurface_radius"].max()) if "subsurface_radius" in surface.terms else 1.0
        losses = list[Fault]()

        def lost(reason: TextureReason, name: str, cause: str | None, /) -> None:
            losses.extend(Fault.of(reason, stem, cause, member=name))

        def told(name: str, /) -> str | None:
            """Why such files lose a property."""
            return self.reasons.get(name, self.reasons.get(""))

        def metric(name: str, /) -> float:
            """Meters in one unit of a property the listing states in micrometers."""
            return 1e-6 if listing.channels[name].code == "um" else 1.0

        def placed(sheet: _Sheet, position: int, /) -> SurfaceLane:
            lane, ends = sheet.file.lanes[position], sheet.levels[position]
            scale = 1.0 / farthest if lane.name == "subsurface_radius_scale" else metric(lane.name)
            return SurfaceLane(Texture(_filename(sheet.file, stem), len(sheet.lanes), sheet.file.color), position, ends.black * scale, ends.white * scale)

        packed = {lane.whole(listing): placed(sheet, position) for sheet in sheets for position, lane in enumerate(sheet.file.lanes)}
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
                lost(TextureReason.APPROXIMATED, term, "Its files hold one value for the whole surface")
            return tuple((plane.mean(axis=(0, 1), dtype=numpy.float64) * (metric(name) if term in fed else 1.0)).tolist())

        def stretched(prefix: str, axis: Plane, /) -> dict[str, tuple[float, ...]]:
            """States the direction of a brushed or turned highlight as one tangent."""
            x, y = axis.mean(axis=(0, 1), dtype=numpy.float64).tolist()
            strength, angle = math.hypot(x, y), 0.5 * math.atan2(y, x)
            if numpy.ptp(axis, axis=(0, 1)).any():
                lost(TextureReason.APPROXIMATED, f"{prefix}_roughness_anisotropy", "Its files hold one direction for the whole surface")
            tangent = "geometry_tangent" if prefix == "specular" else f"geometry_{prefix}_tangent"
            return {f"{prefix}_roughness_anisotropy": (strength,), tangent: (math.cos(angle), math.sin(angle), 0.0)} if strength > 0.0 else {}

        lobes = ("specular", "geometry_normal"), *((("coat", "geometry_coat_normal"),) if "coat_weight" in surface.terms else ())
        terms = {
            **{term: carried(term, plane) for term, plane in surface.terms.items()},
            **{name: values for lobe, _ in lobes for name, values in stretched(lobe, surface.axes[lobe]).items()},
            **{term: tuple(packed[_SLOPES[term], index] for index in range(3)) for _, term in lobes if (_SLOPES[term], 0) in packed},
        }
        height = next((packed[name, 0] for name in ("coat_height", "height") if (name, 0) in packed), None)
        metal, apart = maps["conductor"], maps.returned - maps["conductor"][..., :3] * maps["conductor_weight"]
        if "color" in self.properties and ((metal[..., 3:] > 0.0) & (metal[..., 3:] < 1.0) & (abs(apart) > 1.0 / 255.0)).any():
            lost(TextureReason.APPROXIMATED, "base_color", told("base"))
        for name, held in (("haze", maps.reach("haze")[1, 3] > 0.0 and maps.reach("haze_within")[0, 0] < 1.0), ("haze_within", maps.flashes)):
            if self._joins and held:
                lost(TextureReason.APPROXIMATED, name, told(name))
        if height is None and maps.outermost.shape[:2] != (1, 1):
            lost(TextureReason.OMITTED, "height", told(""))
        elif ("coat_height", 0) not in packed and not numpy.array_equal(maps.outermost, maps["height"]):
            lost(TextureReason.OMITTED, "height", told("height"))
        for name in surface.omitted:
            if (name, 0) not in packed:
                lost(TextureReason.OMITTED, name, told(listing.channels[name].name))
        span = None if maps.pitch is None else (maps.pitch * extent[1], maps.pitch * extent[0])
        document = surface_document(f"material_{stem}", terms, uv_map=maps.uv_map, size=span, height=height, visibility=packed.get(("visibility", 0)))
        return document, tuple(losses)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _filename(file: TextureFile, stem: str, /) -> str:
    return f"{stem}_{file.suffix}.png"


def _daylit(maps: MaterialMaps, /) -> MaterialMaps:
    """Bakes the same unit daylight as the native writers into the two colors of a dielectric."""
    if maps.reach("fluorescence")[1, 3] <= 0.0:
        return maps
    glow = Illumination().colors(maps, maps.openpbr())["fluoresced"]
    base, scattered = maps["base_color"], maps["subsurface_color"]
    values = {name: plane for name, plane in maps.values.items() if name not in {"color", "base_weight", "fluorescence", "fluorescence_band"}}
    values["base_color"] = beside(numpy.minimum(base[..., :3] * base[..., 3:] + glow, 1.0), numpy.ones((1, 1, 1), numpy.float32))
    values["subsurface_color"] = beside(numpy.minimum(scattered[..., :3] + glow, 1.0), scattered[..., 3:])
    return msgspec.structs.replace(
        maps, values=values, limits={name: ends for name, ends in maps.limits.items() if name not in {"color", "base_color", "base_weight", "subsurface_color", "fluorescence", "fluorescence_band"}}
    )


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
