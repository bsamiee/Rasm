"""Texture sets on disk: what the channels of each file hold, one physical window of all of them, and the surface they state."""

from collections.abc import Iterable, Mapping
from functools import cache, cached_property, partial
from itertools import chain, starmap
from pathlib import Path
import re
from types import MappingProxyType
from typing import Final, Self

from expression import Error, Ok, option
from expression.extra.result import catch
import msgspec
import numpy
import OpenImageIO
import PyOpenColorIO
import pypdfium2

from rasm.rasters.analysis.texture import relief
from rasm.rasters.color.processors import space_processor
from rasm.rasters.files.buffers import applied, Depth, reduced
from rasm.rasters.files.formats import Format
from rasm.rasters.files.images import opened, read_file
from rasm.rasters.files.multilayer import Multilayer
from rasm.rasters.frames import unit_vectors
from rasm.records.faults import accumulated, completed, Fault, keyed, named, Outcome, present, Reason
from rasm.records.iterables import grouped
from rasm.records.names import words
from rasm.textures.materials.listing import Channel, listed, Listing, packaged_words, Plane, Shipped, Transform
from rasm.textures.materials.maps import ADDRESSES, COVERAGE, MaterialMaps, PITCH, Window

# --- [VALUES] ---------------------------------------------------------------------------

LAYOUT: Final = "material:texture"
"""Text field in which a file states its own layout."""
BRIGHTNESS: Final = "material:emission_luminance"
"""Text field in which a set states the luminance in cd/m² of a white texel of its light."""
_STORED: Final[Mapping[str, str]] = MappingProxyType({
    "color": "base_color",
    "resolved_roughness": "specular_roughness",
    "joined_roughness": "specular_roughness",
    "coat_resolved_roughness": "coat_roughness",
    "haze_resolved_roughness": "haze_roughness",
    "direction": "anisotropy",
    "joined_direction": "anisotropy",
    "coat_direction": "coat_anisotropy",
    "haze_direction": "haze_anisotropy",
    "geometry_normal": "slope",
    "geometry_coat_normal": "coat_slope",
})
"""Property of a surface that a file states by what follows from it."""
_ENDING: Final = re.compile(r"(?:[\s_.\-]*(?:\d{1,2}k|\d{1,2}bit|\d+|jpe?g|png|exr|tiff?|tga))+$", re.IGNORECASE)
"""Size, format or tile number that ends a file name."""

# --- [TYPES] ----------------------------------------------------------------------------

type _Head = tuple[tuple[int, int], Mapping[str, str]]
"""Columns and rows of a picture, and what it states of itself as text."""


class Lane(msgspec.Struct, frozen=True):
    """One lane of a property by its exchange name, `inverted` where a file holds it from its other end."""

    name: str
    index: int = 0
    inverted: bool = False

    @classmethod
    def of(cls, address: str, /) -> Self:
        """Reads an address such as `-geometry_normal.1`."""
        name, _, index = address.removeprefix("-").partition(".")
        return cls(name, int(index or 0), address.startswith("-"))

    @property
    def stored(self) -> tuple[str, int]:
        """Lane of a surface it states, the same for two files that hold one thing in two ways."""
        return ("geometry_opacity", 0) if (self.name, self.index) == ("color", 3) else (_STORED.get(self.name, self.name), self.index)

    def whole(self, listing: Listing, /) -> tuple[str, int]:
        """The same lane in the widest property of the listing that holds it."""
        name, index = self.stored
        parent, held = listing.subchannels.get(name, (name, slice(0, 0)))
        return parent, held.start + index

    @property
    def field(self) -> str:
        """Text field in which a file states the values of this lane at black and white."""
        return f"material:{self.name}.{self.index}"


class Levels(msgspec.Struct, frozen=True):
    """Values a channel of a file holds at black and at white."""

    black: float = 0.0
    white: float = 1.0

    def coded(self, values: Plane, /) -> Plane:
        """States values as a file stores them, those past either end at that end."""
        return numpy.clip((values - self.black) / ((self.white - self.black) or 1.0), 0.0, 1.0)

    def valued(self, coded: Plane, /) -> Plane:
        """States what a file stores as values."""
        return self.black + (self.white - self.black) * coded


class TextureFile(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, dict=True):
    """What the channels of one image file hold.

    - `suffix`: Name of the file after that of the surface
    - `channels`: Lane of a property for each channel, such as `base_metalness` or `-geometry_normal.1`
    - `color`: Whether its first three channels are coded for a display
    - `assumed`: Lanes a name leaves open, which can run either way
    """

    suffix: str
    channels: tuple[str, ...]
    color: bool = False
    depth: str = Depth.UINT8.name
    assumed: tuple[str, ...] = ()

    @cached_property
    def lanes(self) -> tuple[Lane, ...]:
        """Lane of each channel."""
        return tuple(map(Lane.of, self.channels))

    def bounds(self, listing: Listing, /) -> tuple[tuple[float, float] | None, ...]:
        """Values each channel holds at black and white where the file states none, `None` for a property without bounds."""
        far = numpy.finfo(numpy.float32).max

        def ends(position: int, lane: Lane, /) -> tuple[float, float] | None:
            match listing.channels.get(lane.name):
                case _ if self.color and position < 3:
                    return 0.0, 1.0
                case Channel(least=float(least), most=float(most)) as held if -far < least and most < far:
                    return (0.0, 1.0) if held.color or (held.transform is Transform.AXIS and lane.index == 0) else (least, most)
                case _:
                    return None

        return tuple(starmap(ends, enumerate(self.lanes)))

    def levels(self, listing: Listing, fields: Mapping[str, str], /) -> tuple[Levels, ...]:
        """Reads the ends of each channel from the text `fields` of the file, else from the bounds of the listing, else as 0 and 1."""
        stated = (
            msgspec.json.decode(fields[lane.field], type=tuple[float, float]) if lane.field in fields else ends or (0.0, 1.0) for lane, ends in zip(self.lanes, self.bounds(listing), strict=True)
        )
        return tuple(Levels(*(reversed(ends) if lane.inverted else ends)) for lane, ends in zip(self.lanes, stated, strict=True))

    def holds(self, name: str, /) -> bool:
        """Whether a channel states a property of the surface."""
        return any(lane.stored[0] == name for lane in self.lanes)

    def settled(self, *, turned: bool = False) -> Self:
        """The same layout with nothing left open, the lanes that were running the other way where they are `turned`."""
        flipped = {channel: channel.removeprefix("-") if channel.startswith("-") else f"-{channel}" for channel in self.assumed if turned}
        return msgspec.structs.replace(self, channels=tuple(flipped.get(channel, channel) for channel in self.channels), assumed=())


class Area(msgspec.Struct, frozen=True):
    """Rectangle of a surface in meters from its top left."""

    left: float
    top: float
    width: float
    height: float


class HeightRange(msgspec.Struct, frozen=True):
    """What the height map of a set stands for.

    - `depth`: Meters its full range spans, 0 where nothing states or measures it
    - `level`: Share of that range all but the highest 2 texels in 1,000 lie under
    - `agreement`: Correlation of its slopes with those of the normal map, near 0 for heights made up from the color, `None` without a normal map
    """

    depth: float
    level: float
    agreement: float | None = None


class TextureSet(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Files that each hold some properties of the same rectangle of a surface.

    - `extents`: Columns and rows of each file
    - `size`: Meters the surface spans across and down
    - `fields`: What the files state of themselves as text, by name
    - `unmatched`: Files whose names tell nothing, or nothing another file does not hold already
    """

    files: Mapping[Path, TextureFile]
    extents: Mapping[Path, tuple[int, int]]
    size: tuple[float, float] | None = None
    fields: Mapping[Path, Mapping[str, str]] = MappingProxyType({})
    unmatched: tuple[Path, ...] = ()

    @classmethod
    def read(cls, paths: Iterable[Path], /, *, size: tuple[float, float] | None = None, names: Mapping[str, str | TextureFile] = MappingProxyType({}), listing: Listing | None = None) -> Outcome[Self]:
        """Sorts files by what they state of themselves, or else by what their names tell, `names` adding words of one's own as `texture_files` takes them.

        Of two files that hold one thing, that whose values run the usual way stays. A normal map that could
        point down as well as up is read to see which.

        Returns:
            The set, its `size` where none is given that of files which state theirs, or a fault where no file tells what it holds.
        """
        listed = tuple(dict.fromkeys(paths))

        def headed(path: Path, file: TextureFile | None, /) -> Outcome[_Head]:
            """Reads the size of a picture and what it states of itself. One whose name tells nothing may be no picture at all."""

            def stated(image: OpenImageIO.ImageInput, /) -> Outcome[_Head]:
                spec = image.spec()
                return Ok(((spec.width, spec.height), {held.name: held.value for held in spec.extra_attribs if held.name.startswith("material:") and isinstance(held.value, str)}))

            head = opened(path, stated)
            return head if file is not None or head.is_ok() else Ok(((0, 0), {}))

        def chosen(told: Mapping[Path, TextureFile | None], heads: Mapping[Path, _Head], /) -> Outcome[Self]:
            own = {path: layout for path, (_, texts) in heads.items() if (layout := _layout(texts.get(LAYOUT, ""))) is not None}
            held = {path: file for path, file in {**told, **own}.items() if file is not None}
            ranked = sorted(held, key=lambda path: (path not in own, any(lane.inverted for lane in held[path].lanes), held[path].suffix == "bump"))
            lanes = {path: frozenset(lane.stored for lane in held[path].lanes) for path in ranked}
            earlier = {path: frozenset(chain.from_iterable(lanes[other] for other in ranked[:index])) for index, path in enumerate(ranked)}
            kept = {path: file for path, file in held.items() if not lanes[path] <= earlier[path]}
            if not kept:
                return Error(Fault.of(Reason.ABSENT, listed, member="texture maps"))
            extents, fields = {path: heads[path][0] for path in kept}, {path: heads[path][1] for path in kept if heads[path][1]}
            return keyed((path, upright(path, file)) for path, file in kept.items()).map(
                lambda files: cls(files=files, extents=extents, fields=fields, unmatched=tuple(path for path in listed if path not in kept))
            )

        def sized(held: Self, /) -> Self:
            pitch = next((float(texts[PITCH]) for texts in held.fields.values() if PITCH in texts), None)
            columns, rows = held.native
            return msgspec.structs.replace(held, size=size or (None if pitch is None else (columns * pitch, rows * pitch)))

        told = texture_files((path for path in listed if path.suffix.casefold() in _suffixes()), names=names, listing=listing)
        return told.bind(lambda files: keyed((path, headed(path, file)) for path, file in files.items()).bind(partial(chosen, files))).map(sized)

    # --- [WINDOWS]

    @cached_property
    def native(self) -> tuple[int, int]:
        """Columns and rows of the least detailed file. One under a quarter of the finest holds next to nothing, so it follows the others."""
        finest = max(map(max, self.extents.values()))
        columns, rows = zip(*(extent for extent in self.extents.values() if 4 * max(extent) >= finest), strict=True)
        return min(columns), min(rows)

    @property
    def texel(self) -> float | None:
        """Meters between the texels of the least detailed file, the wider of the two directions."""
        return None if self.size is None else max(meters / texels for meters, texels in zip(self.size, self.native, strict=True))

    def window(self, area: Area | Window | None = None, path: Path | None = None, /) -> Window:
        """Texels of the least detailed file nearest to an area, or the same rectangle of another file. A window counts those texels itself and needs no size."""
        match area, self.size:
            case Window(left, top, width, height), _:
                across, down = (_snapped(*span, texels, texels) for span, texels in zip(((left, width), (top, height)), self.native, strict=True))
            case Area(left, top, width, height), (float() | int(), float() | int()) as size:
                across, down = (_snapped(*span, texels, meters) for span, texels, meters in zip(((left, width), (top, height)), self.native, size, strict=True))
            case _:
                across, down = ((0, texels) for texels in self.native)
        if path is not None:
            across, down = (tuple(round(edge * texels / native) for edge in span) for span, native, texels in zip((across, down), self.native, self.extents[path], strict=True))
        return Window(across[0], down[0], max(1, across[1]), max(1, down[1]))

    def covered(self, area: Area | Window | None = None, /) -> tuple[float, float] | None:
        """Meters across and down of the texels an area takes."""
        window = self.window(area)
        return None if self.size is None else (window.width * self.size[0] / self.native[0], window.height * self.size[1] / self.native[1])

    def cut(self, areas: Mapping[Path, Area | Window], /, *, texels: int | None = None) -> Outcome[tuple[Self, ...]]:
        """Cuts one area out of every file into each folder, at native density or at most `texels` on the longer side, never enlarged.

        An area in meters takes the nearest texels, and a window names those of the least detailed file.
        Files are read once each and keep their name, pixel type and metadata.

        Returns:
            A set for each folder, its size that of the texels it holds.
        """
        straight = OpenImageIO.ImageSpec()
        straight.attribute("oiio:UnassociatedAlpha", 1)

        def texts(path: Path, area: Area | Window, columns: int, /) -> dict[str, str]:
            """States where the texels of a piece lie, and that it goes on nowhere it was cut."""
            window, span = self.window(area), self.covered(area)
            edges = zip(ADDRESSES, (window.height, window.width), reversed(self.native), strict=True)
            placed = {} if span is None else {PITCH: str(span[0] / columns)}
            return {**self.fields.get(path, {}), LAYOUT: msgspec.json.encode(self.files[path]).decode(), **placed, **{name: "clamp" for name, held, whole in edges if held < whole}}

        def pieces(path: Path, /) -> Outcome[tuple[tuple[Path, _Head], ...]]:
            image = OpenImageIO.ImageBuf(str(path), 0, 0, straight)
            header = image.spec()
            coded = header.format.basetype in {OpenImageIO.UINT8, OpenImageIO.UINT16} and header.nchannels <= 4
            suffix = ".png" if coded else ".exr" if header.format.basetype in {OpenImageIO.HALF, OpenImageIO.FLOAT} and path.suffix.casefold() == ".exr" else ".tif"

            def piece(folder: Path, area: Area | Window, /) -> Outcome[tuple[Path, _Head]]:
                part, target = _part(image, self.window(area, path), texels), folder / f"{path.stem}{suffix}"
                size = part.spec().width, part.spec().height
                stated = texts(path, area, size[0])
                for name, text in stated.items():
                    part.specmod().attribute(name, text)
                folder.mkdir(parents=True, exist_ok=True)
                return Ok((target, (size, stated))) if part.write(str(target)) else Error(Fault.of(Reason.UNWRITABLE, target, part.geterror() or image.geterror()))

            return completed(starmap(piece, areas.items()))

        def gathered(rows: tuple[tuple[tuple[Path, _Head], ...], ...], /) -> tuple[Self, ...]:
            sets = zip(areas.values(), zip(*rows, strict=True), strict=True)
            return tuple(
                msgspec.structs.replace(
                    self,
                    files={path: file for file, (path, _) in zip(self.files.values(), row, strict=True)},
                    extents={path: size for path, (size, _) in row},
                    size=self.covered(area),
                    fields={path: stated for path, (_, stated) in row},
                )
                for area, row in sets
            )

        return completed(map(pieces, self.files)).map(gathered)

    # --- [PLANES]

    def planes(self, area: Area | Window | None = None, /, *, texels: int | None = None, listing: Listing | None = None) -> Outcome[Mapping[str, Plane]]:
        """Reads an area of every file on one raster, that of the least detailed one or at most `texels` on the longer side.

        Colors are linear Rec.709, and every value is in the unit of its property where the file or the
        listing states its range, else from 0 to 1.

        Returns:
            Planes of one shape by the property the files name, a lane that none holds at the value of an untouched surface.
        """
        return listed(listing).bind(lambda held: self._lanes(area, texels, held).map(lambda lanes: _planes(lanes, held)))

    def _lanes(self, area: Area | Window | None, texels: int | None, listing: Listing, /) -> Outcome[dict[Lane, Plane]]:
        window = self.window(area)
        scale = 1.0 if texels is None else min(1.0, texels / max(window.width, window.height))
        shape = max(1, round(window.height * scale)), max(1, round(window.width * scale))
        apart = any(file.holds("geometry_opacity") for file in self.files.values())

        def split(file: TextureFile, fields: Mapping[str, str], pixels: Plane, /) -> dict[Lane, Plane]:
            count = pixels.shape[-1]
            whole = pixels[..., [0, 0, 0]] if file.color and count < 3 else pixels
            clear = not apart and count in {2, 4} and len(file.lanes) == 3 and file.holds("base_color") and pixels[..., -1].min() < 1.0
            held = zip(file.lanes, file.levels(listing, fields), numpy.moveaxis(whole, -1, 0), strict=False)
            return ({Lane("geometry_opacity"): pixels[..., -1]} if clear else {}) | {Lane(lane.name, lane.index): levels.valued(coded) for lane, levels, coded in held if lane.name in listing.channels}

        def read(path: Path, file: TextureFile, /) -> Outcome[dict[Lane, Plane]]:
            fitted = read_plane(path, color=file.color).bind(lambda pixels: _fitted(pixels[self.window(area, path).texels()], shape))
            return fitted.map(partial(split, file, self.fields.get(path, {})))

        return completed(starmap(read, self.files.items())).map(lambda rows: {lane: plane for row in reversed(rows) for lane, plane in row.items()})

    def relief(self, area: Area | Window | None = None, /, *, texels: int = 2048, listing: Listing | None = None) -> Outcome[HeightRange]:
        """Measures what the height map stands for on an area, from what its file states or the slopes of the normal map over the same meters."""
        span = self.covered(area)
        return self.planes(area, texels=texels, listing=listing).map(lambda planes: _measured(planes, span, self._heights))

    @property
    def _heights(self) -> Levels | None:
        """Meters the height map holds at black and white, where a file states them."""
        field = Lane("height").field
        return next((Levels(*msgspec.json.decode(texts[field], type=tuple[float, float])) for texts in self.fields.values() if field in texts), None)

    def maps(
        self, area: Area | Window | None = None, /, *, depth: float | None = None, agreement: float = 0.5, white_luminance: float = 203.0, listing: Listing | None = None
    ) -> Outcome[MaterialMaps]:
        """States the set as surface properties, which every bake, tile and texture set reads.

        - `depth`: Meters the full range of the height map stands for. Left out, the file states it, or the normal map decides, and heights that agree with it less than `agreement` stay out
        - `white_luminance`: Luminance in cd/m² of a white emission texel where the set states none

        Returns:
            Properties at the density of the least detailed file, on the UV layer the set states or on none. An area of it repeats along no edge it was cut at.
        """
        span, part, heights = self.covered(area), self.window(area), self._heights
        fields = dict(chain.from_iterable(texts.items() for texts in reversed(tuple(self.fields.values()))))

        def raised(planes: Mapping[str, Plane], /) -> dict[str, Plane]:
            if "height" not in planes or (heights is not None and depth is None):
                return {name: planes[name] for name in ("height",) if name in planes}
            found = _measured(planes, span, heights)
            meters = depth if depth is not None else found.depth if (found.agreement or 0.0) >= agreement else 0.0
            return {"height": meters * ((heights or Levels()).coded(planes["height"]) - found.level)} if meters > 0.0 else {}

        def stated(lanes: dict[Lane, Plane], held: Listing, /) -> Outcome[MaterialMaps]:
            planes = _planes(lanes, held)
            shape = next(iter(planes.values())).shape[:2]
            surface = _surface(lanes, planes, float(fields.get(BRIGHTNESS, white_luminance)), held) | raised(planes) | {COVERAGE: numpy.ones((*shape, 1), numpy.float32)}

            def placed(maps: MaterialMaps, /) -> MaterialMaps:
                rows, columns = (repeated and whole for repeated, whole in zip(maps.repeats, (part.height == self.native[1], part.width == self.native[0]), strict=True))
                return msgspec.structs.replace(maps, pitch=None if span is None else max(span[0] / shape[1], span[1] / shape[0]), repeats=(rows, columns))

            return MaterialMaps.of(held, surface.items()).described(fields).map(placed)

        return listed(listing).bind(lambda held: self._lanes(area, None, held).bind(lambda lanes: stated(lanes, held)))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [NAMES]


def texture_files(paths: Iterable[Path], /, *, names: Mapping[str, str | TextureFile] = MappingProxyType({}), listing: Listing | None = None) -> Outcome[dict[Path, TextureFile | None]]:
    """Tells what each file of one surface holds by its name.

    `names` adds words of one's own, each for a kind of file the listing states or for a layout, as
    `{"nrm": "normal", "pck": TextureFile(suffix="pck", channels=("height", "joined_roughness", "visibility"))}`.

    The word nearest the end decides, and the longest one there, before a size, a format or the number of
    a tile. A word all files share and go on from differently belongs to the surface, as `metal` does in
    `rusty_metal_roughness` beside `rusty_metal_albedo`. A word several files end on gives way to the
    one before where that tells color from another kind, as the workflow does in `wall_col_metalness` beside
    `wall_nrm_metalness`. Letters at the end count only where a color and
    a normal map are both told, as `wall-n` and `wall-s` can be two sides of a house. Letters packed into a
    word count in capitals, `ORM`, and in small ones beside a map told by its word, as `brass_rod` and
    `iron_arm` can be photographs. A single file whose name tells nothing is the color where no other file
    is and every other name goes on from its own.

    The words are those of `listing`, else those every install holds. A layout of one's own is held against the
    properties of a listing, the packaged one where none is given.

    Returns:
        Layout of each file, `None` where its name tells nothing, or a fault for a kind or a property nothing has.
    """
    stems = {path: _ENDING.sub("", path.stem) for path in paths}
    spelled = {path: words(stem) for path, stem in stems.items()}
    leads = {(_text(name[:end]), name[end].casefold()) for name in spelled.values() for end in range(1, len(name)) if name[end][0].isalpha()}

    def parted(name: tuple[str, ...], end: int, /) -> bool:
        """Whether other files share the first words of a name and go on from there with another."""
        following = name[end].casefold() if end < len(name) else ""
        return (not following or following[0].isalpha()) and any(lead == _text(name[:end]) and word != following for lead, word in leads)

    def belongs(name: tuple[str, ...], first: int, count: int, file: TextureFile, /) -> bool:
        """Whether words that name a kind of file are part of what the surface is called."""
        mixed = len({lane.name for lane in file.lanes}) > 1
        return (first == 0 and parted(name, count)) or (mixed and any(parted(name, end) for end in range(first + 1, first + count)))

    def added(held: Shipped, /) -> Outcome[dict[str, TextureFile]]:
        """Finds what each word of one's own stands for."""

        def layout(meant: str | TextureFile, /) -> Outcome[TextureFile]:
            if isinstance(meant, str):
                return named("texture files", meant, _kinds(held)).map(lambda kind: kind[0])
            return listed(listing).bind(lambda whole: accumulated(whole.channel(lane.name) for lane in meant.lanes)).map(lambda _: meant)

        return keyed((_text(words(word)), layout(meant)) for word, meant in names.items())

    def settled(held: Shipped, own: Mapping[str, TextureFile], /) -> dict[Path, TextureFile | None]:
        kinds = _kinds(held)
        letters, whole = ({word: kind[0] for kind in kinds.values() for word in kind[place]} for place in (2, 1))

        def told(name: tuple[str, ...], stem: str, first: int, count: int, /) -> tuple[TextureFile, int] | None:
            """What some words of a name tell, and how many letters they are where each stands for a channel, 0 for words."""
            text = _text(name[first : first + count])
            alone = re.search(rf"(?<![^\W_]){re.escape(name[first])}(?![^\W_])", stem) is not None
            if len(text) == 1:
                file = own.get(text) or letters.get(text) if alone and first + count == len(name) else None
                return None if file is None else (file, int(text not in own))
            word = own.get(text) or whole.get(text) or (whole.get(text.removesuffix("map")) if len(text) > 4 else None)
            file = _packed(text, held) if word is None and count == 1 and (alone or name[first].isupper()) else word
            return None if file is None else (file, 0 if word is not None or name[first].isupper() else len(text))

        def tells(name: tuple[str, ...], stem: str, /) -> dict[str, tuple[int, int, tuple[TextureFile, int]]]:
            """Finds every kind a name tells, by the text from its word to the end."""
            spans = ((first, count) for count in range(1, len(name) + 1) for first in range(len(name) - count + 1))
            found = ((first, count, row) for first, count in spans if (row := told(name, stem, first, count)) is not None and not belongs(name, first, count, row[0]))
            return {_text(name[first:]): (first + count, count, row) for first, count, row in found}

        def nearest(rows: Iterable[tuple[int, int, tuple[TextureFile, int]]], /) -> tuple[TextureFile, int] | None:
            return max(rows, key=lambda row: row[:2], default=(0, 0, None))[2]

        found = {path: tells(spelled[path], stem) for path, stem in stems.items()}
        earlier = grouped((ending, row[0]) for rows in found.values() for ending, (end, count, _) in rows.items() if (row := nearest(held for held in rows.values() if held[0] <= end - count)))
        shared = {ending for ending, files in earlier.items() if len({file.suffix for file in files}) > 1 and any(file.holds("base_color") for file in files)}
        rows = {path: nearest(row for ending, row in kinds_told.items() if ending not in shared) for path, kinds_told in found.items()}
        both = all(any(row is not None and row[0].holds(name) for row in rows.values()) for name in ("base_color", "slope"))
        beside = both or any(row is not None and not row[1] for row in rows.values())
        files = {path: None if row is None or not (both if row[1] == 1 else beside) else row[0] for path, row in rows.items()}
        colored = any(file is not None and file.holds("base_color") for file in files.values())
        match tuple(path for path, file in files.items() if file is None):
            case (lone,) if not colored and all(_text(name).startswith(_text(spelled[lone])) for name in spelled.values()):
                return files | {lone: kinds["color"][0]}
            case _:
                return files

    told_by: Outcome[Shipped] = packaged_words() if listing is None else Ok(listing)
    return told_by.bind(lambda held: added(held).map(partial(settled, held)))


def upright(path: Path, file: TextureFile, /) -> Outcome[TextureFile]:
    """Settles which way the lanes run that a name leaves open, by reading a normal map: the slopes of a real surface have no curl."""

    def seen(pixels: Plane, /) -> TextureFile:
        slopes = _slopes(_unit(2.0 * pixels - 1.0))
        first, second = numpy.gradient(slopes[..., 0], axis=0), numpy.gradient(slopes[..., 1], axis=1)
        spread = float(numpy.sqrt((first**2).mean() * (second**2).mean()))
        return file.settled(turned=float((first * second).mean()) < -0.02 * spread)

    def coarse(pixels: Plane, /) -> Outcome[Plane]:
        whole = pixels[..., :3] if min(pixels.shape[:2]) > 1 else pixels[..., :3].repeat(2, axis=0).repeat(2, axis=1)
        rows, columns = (max(2, size // max(1, max(whole.shape[:2]) // 512)) for size in whole.shape[:2])
        return _fitted(whole, (rows, columns))

    return read_plane(path, color=False).bind(coarse).map(seen) if file.assumed else Ok(file)


@cache
def _suffixes() -> frozenset[str]:
    """Endings of the files a picture can be read from."""
    return frozenset(chain.from_iterable(form.suffixes for form in Format.readable()))


def _text(spelled: tuple[str, ...], /) -> str:
    return "".join(spelled).casefold()


@cache
def _kinds(listing: Shipped, /) -> Mapping[str, tuple[TextureFile, tuple[str, ...], tuple[str, ...]]]:
    """Layout of each kind of file the listing states, with the words and the final letters that name it."""
    rows = msgspec.convert(listing.file_names, dict[str, dict[str, object]])
    return {
        name: (
            msgspec.convert({**row, "suffix": name}, TextureFile),
            tuple(_text(words(word)) for word in msgspec.convert(row["names"], tuple[str, ...])),
            msgspec.convert(row.get("final_letters", ()), tuple[str, ...]),
        )
        for name, row in rows.items()
    }


def _packed(letters: str, listing: Shipped, /) -> TextureFile | None:
    """Reads a word whose letters stand for one property in each of three or four channels, `AO` for one, `None` unless one of them is roughness and no two are alike."""
    channels = tuple(listing.packed_letters.get(letter, "") for letter in letters.replace("ao", "o"))
    file = TextureFile(suffix=letters, channels=channels)
    return file if len(channels) in {3, 4} and all(channels) and file.holds("specular_roughness") and len({lane.stored for lane in file.lanes}) == len(channels) else None


def _layout(text: str, /) -> TextureFile | None:
    """Layout a file states of itself."""
    return catch(msgspec.json.Decoder(TextureFile).decode, exception=msgspec.DecodeError)(text).default_value(None) if text else None


# --- [WINDOWS]


def _snapped(start: float, extent: float, texels: int, meters: float, /) -> tuple[int, int]:
    """First texel and count nearest to a length, kept inside the raster."""
    count = max(1, min(texels, round(texels * extent / meters)))
    return min(max(round(start / meters * texels), 0), texels - count), count


def _part(image: OpenImageIO.ImageBuf, window: Window, texels: int | None, /) -> OpenImageIO.ImageBuf:
    """Cuts a window out of a picture, at most `texels` on its longer side."""
    left, top, longer = image.spec().x + window.left, image.spec().y + window.top, max(window.width, window.height)
    part = OpenImageIO.ImageBufAlgo.cut(image, OpenImageIO.ROI(left, left + window.width, top, top + window.height))
    if texels is None or longer <= texels:
        return part
    return OpenImageIO.ImageBufAlgo.resize(part, roi=OpenImageIO.ROI(0, max(1, round(window.width * texels / longer)), 0, max(1, round(window.height * texels / longer))))


# --- [PLANES]


@cache
def color_config() -> PyOpenColorIO.Config:
    """Color spaces files are read and written in."""
    return PyOpenColorIO.Config.CreateFromBuiltinConfig("cg-config-latest")


def read_plane(path: Path, /, *, color: bool, page: int = 0, layer: str = "") -> Outcome[Plane]:
    """Reads one page or named layer as linear Rec.709 color or as stored values."""
    config = color_config()

    def part(file: Multilayer) -> Outcome[int]:
        return present(path, layer, next((held.part for held in file.layers if held.title == layer), None))

    def read(index: int) -> Outcome[Plane]:
        result = read_file(path, config, subimage=index, straight=color, colorspace=None if color else PyOpenColorIO.ROLE_DATA)
        return result.bind(
            lambda image: space_processor(config, image.colorspace, "lin_rec709").map(lambda cpu: image.transformed(cpu, "lin_rec709", straight=True).pixels) if color else Ok(image.pixels)
        )

    if path.suffix.lower() in {".pdf", ".ai"}:
        try:
            with pypdfium2.PdfDocument(path) as document:
                bitmap = document[page].render(rev_byteorder=True)
                plane = numpy.divide(bitmap.to_numpy(), 255, dtype=numpy.float32)
        except (OSError, IndexError, pypdfium2.PdfiumError) as error:
            return Error(Fault.of(Reason.UNREADABLE, path, error))
        return space_processor(config, "srgb_tx", "lin_rec709").map(lambda cpu: applied(cpu, plane, straight=True)) if color else Ok(plane)
    return Multilayer.read(path).bind(part).bind(read) if layer else read(page)


def _fitted(pixels: Plane, shape: tuple[int, int], /) -> Outcome[Plane]:
    """Averages a plane down to rows and columns, or blends between its pixels where it has fewer."""
    rows, columns = pixels.shape[:2]
    if (rows, columns) == shape:
        return Ok(pixels)
    held = numpy.ascontiguousarray(pixels)
    if rows >= shape[0] and columns >= shape[1]:
        return reduced(held, (0.0, 0.0, columns, rows), (shape[1], shape[0]))
    larger = OpenImageIO.ImageBufAlgo.resize(OpenImageIO.ImageBuf(held), "triangle", roi=OpenImageIO.ROI(0, shape[1], 0, shape[0]))
    return option.of_optional(larger.get_pixels(OpenImageIO.FLOAT)).to_result_with(lambda: Fault.of(Reason.FAILED, "texture", larger.geterror())).map(lambda plane: plane.reshape(*shape, -1))


def _planes(lanes: Mapping[Lane, Plane], listing: Listing, /) -> dict[str, Plane]:
    """Joins lanes by property, one that none states at the value of an untouched surface and directions one long."""

    def whole(name: str, /) -> Plane:
        held = {lane.index: plane for lane, plane in lanes.items() if lane.name == name}
        shape = next(iter(held.values())).shape
        if listing.channels[name].transform is Transform.DIRECTION_UP:
            return _unit(numpy.stack([held.get(index, numpy.zeros(shape, numpy.float32)) for index in range(3 if 2 in held else 2)], axis=-1, dtype=numpy.float32))
        return numpy.stack([held.get(index, numpy.full(shape, value, numpy.float32)) for index, value in enumerate(listing.channels[name].unformed)], axis=-1, dtype=numpy.float32)

    return {name: whole(name) for name in dict.fromkeys(lane.name for lane in lanes)}


def _unit(directions: Plane, /) -> Plane:
    """Makes directions one long, finding the third component of those that state two."""
    sideways = directions[..., :2]
    outward = directions[..., 2:3] if directions.shape[-1] > 2 else numpy.sqrt(numpy.maximum(1.0 - (sideways**2).sum(axis=-1, keepdims=True), 0.0))
    normal = numpy.concatenate((sideways, outward), axis=-1)
    return unit_vectors(normal, minimum=float(numpy.finfo(numpy.float32).tiny))


def _slopes(normal: Plane, /) -> Plane:
    """Rise to the right and down of a surface that faces some way, y up."""
    rise: Plane = normal[..., :2] * numpy.array((-1.0, 1.0), numpy.float32)
    rise /= numpy.maximum(normal[..., 2:], 0.05)
    return rise


def _surface(lanes: Mapping[Lane, Plane], planes: Mapping[str, Plane], brightness: float, listing: Listing, /) -> dict[str, Plane]:
    """Restates what some files hold as the stored properties of a surface, one color standing for its body and its metal.

    Returns:
        Planes by property. A color of a layer the surface can lack, as of a sheen or a glow, weighs what its strongest band holds where no file states the weight.
    """
    one = numpy.ones(next(iter(lanes.values())).shape, numpy.float32)
    turned = {name for name in planes if listing.channels[name].transform in {Transform.DIRECTION_UP, Transform.AXIS}}
    straight = {Lane(*lane.stored): plane for lane, plane in lanes.items() if lane.name not in turned | {"height"}}
    metal = {Lane("conductor", lane.index): plane for lane, plane in lanes.items() if lane.name == "color" and lane.index < 3}
    unweighed = {name for name in dict.fromkeys(lane.name for lane in straight) if listing.channels[name].color and listing.channels[name].lanes == 4 and Lane(name, 3) not in straight}
    strongest = {name: numpy.maximum.reduce([plane for lane, plane in straight.items() if lane.name == name]) for name in unweighed if listing.channels[name].unformed[3] == 0.0}
    weights = {Lane(name, 3): strongest.get(name, one) * numpy.float32(brightness if name == "emission_color" else 1.0) for name in unweighed}
    tints = {lane: numpy.divide(plane, strongest[lane.name], out=numpy.ones_like(plane), where=strongest[lane.name] > 0.0) for lane, plane in straight.items() if lane.name in strongest}
    whole = _planes({Lane(*lane.whole(listing)): plane for lane, plane in (weights | metal | straight | tints).items()}, listing)

    def moment(axis: Plane, /) -> Plane:
        """Turns the strength and angle of a stretched highlight, y up, into the moment of its slopes, y down."""
        narrow, angle = (1.0 - axis[..., 0]) ** 2, 2.0 * axis[..., 1]
        length = (1.0 - narrow) / (1.0 + narrow)
        return numpy.stack((length * numpy.cos(angle), -length * numpy.sin(angle)), axis=-1)

    facings = {name: planes[name] for name in turned if listing.channels[name].transform is Transform.DIRECTION_UP and name in _STORED}
    return whole | facings | {_STORED[name]: _slopes(planes[name]) if name in facings else moment(planes[name]) for name in turned if name in _STORED}


def _measured(planes: Mapping[str, Plane], span: tuple[float, float] | None, stated: Levels | None, /) -> HeightRange:
    """Measures the heights of an area against the range a file states for them, or else against the normals there."""
    heights, normal = planes.get("height"), planes.get("geometry_normal")
    if heights is None:
        return HeightRange(depth=0.0, level=1.0)
    level = float(numpy.percentile((stated or Levels()).coded(heights[..., 0]), 99.8))
    if stated is not None:
        return HeightRange(depth=stated.white - stated.black, level=level)
    rows, columns = heights.shape[:2]
    side = min(rows, columns)
    if normal is None or span is None or side < 2:
        return HeightRange(depth=0.0, level=level)
    depth, agreement = relief(heights[:side, :side, 0], 0.5 * normal[:side, :side, :2] + 0.5, side * span[0] / columns)
    return HeightRange(depth=max(depth, 0.0), level=level, agreement=agreement)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Area", "HeightRange", "TextureFile", "TextureSet", "read_plane", "texture_files", "upright"]
