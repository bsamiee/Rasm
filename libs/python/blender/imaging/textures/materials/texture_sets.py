"""Texture sets on disk: what the channels of each file hold, one physical window of all of them, and the surface they state."""

from collections.abc import Callable, Container, Iterable, Mapping
from functools import cache, cached_property, lru_cache, partial
from itertools import chain, count, starmap
from pathlib import Path
import re
from types import MappingProxyType
from typing import Annotated, Final, override, Self

from expression import Error, Ok
import msgspec
import numpy
import OpenImageIO
import PyOpenColorIO
import pypdfium2

from rasm.rasters.analysis.texture import relief
from rasm.rasters.color.lattices import SingleFloat
from rasm.rasters.color.processors import space_processor
from rasm.rasters.files.buffers import applied, Depth, pixels, reduced
from rasm.rasters.files.formats import Format
from rasm.rasters.files.images import opened, read_file
from rasm.rasters.files.multilayer import Multilayer
from rasm.rasters.frames import unit_vectors
from rasm.records.faults import accumulated, combined, completed, Fault, keyed, named, Outcome, present, Reason
from rasm.records.fields import Positive
from rasm.records.iterables import grouped
from rasm.records.names import words
from rasm.textures.materials.listing import Channel, listed, Listing, packaged_words, Plane, Shipped, Transform
from rasm.textures.materials.maps import ADDRESSES, COMPONENTS, decoded_field, MaterialMaps, PITCH, STORED, Window

# --- [VALUES] ---------------------------------------------------------------------------

LAYOUT: Final = "material:texture"
"""Text field in which a file states its own layout."""

BRIGHTNESS: Final = "material:emission_luminance"
"""Text field in which a set states the luminance in cd/m² of a white texel of its light."""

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
        return ("geometry_opacity", 0) if (self.name, self.index) == ("color", 3) else (STORED.get(self.name, self.name), self.index)

    @property
    def field(self) -> str:
        """Text field in which a file states the values of this lane at black and white."""
        return f"material:{self}"

    @override
    def __str__(self) -> str:
        """Address of its component, as `geometry_normal.1` whichever way it runs."""
        return f"{self.name}.{self.index}"

    def levels(self, bounds: "Levels", /) -> "Levels":
        """Orients the interval to the order this lane stores."""
        return Levels(bounds.white, bounds.black) if self.inverted else bounds

    def fits(self, listing: Listing | None, /) -> bool:
        """Whether this component belongs to its property, when a listing is available."""
        return listing is None or (self.name in listing.channels and 0 <= self.index < listing.channels[self.name].lanes)

    def address(self, listing: Listing | None = None, /) -> "Lane":
        """Component it states whichever way it runs, by the widest property of a listing that holds it."""
        parent, held = (self.name, slice(0, 0)) if listing is None else listing.subchannels.get(self.name, (self.name, slice(0, 0)))
        return Lane(parent, held.start + self.index)

    def bounds(self, listing: Listing, /) -> "Levels | None":
        """Values a file holds at black and white where it states none, `None` for a property without bounds."""
        far = numpy.finfo(numpy.float32).max
        match listing.channels.get(self.name):
            case Channel(color=True) if self.index < 3 or self.name in {"color", "conductor"}:
                return Levels()
            case Channel(least=float(least), most=float(most)) as held if -far < least and most < far:
                return Levels() if held.transform is Transform.AXIS and self.index == 0 else Levels(least, most)
            case _:
                return None


class Levels(msgspec.Struct, frozen=True, array_like=True):
    """Values a channel of a file holds at black and at white, as text a list of the two."""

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
    channels: Annotated[tuple[Annotated[str, msgspec.Meta(pattern=r"^-?\w+(\.\d)?$")], ...], msgspec.Meta(min_length=1, max_length=4)]
    color: bool = False
    depth: str = Depth.UINT8.name
    assumed: tuple[str, ...] = ()

    @cached_property
    def lanes(self) -> tuple[Lane, ...]:
        """Lane of each channel."""
        return tuple(map(Lane.of, self.channels))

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

        A file stays where one of its channels is the best of its component, as `selected` tells. A normal map that could
        point down as well as up is read to see which.

        Returns:
            The set, its `size` where none is given that of files which state theirs, or a fault where no file tells what it holds or one states an unknown depth.
        """
        candidates = tuple(dict.fromkeys(paths))

        def headed(path: Path, file: TextureFile | None, /) -> Outcome[_Head]:
            """Reads the size of a picture and what it states of itself. One whose name tells nothing may be no picture at all."""

            def stated(image: OpenImageIO.ImageInput, /) -> Outcome[_Head]:
                spec = image.spec()
                return Ok(((spec.width, spec.height), {held.name: held.value for held in spec.extra_attribs if held.name.startswith("material:") and isinstance(held.value, str)}))

            head = opened(path, stated)
            return head if file is not None or head.is_ok() else Ok(((0, 0), {}))

        def chosen(told: Mapping[Path, TextureFile | None], heads: Mapping[Path, _Head], /) -> Outcome[Self]:
            layouts = {path: file for path, (_, texts) in heads.items() if LAYOUT in texts and (file := _layout(texts[LAYOUT])) is not None}
            schema = listed(listing).default_value(None) if layouts else listing
            own = {path: file for path, file in layouts.items() if schema is not None and all(lane.fits(schema) for lane in file.lanes)}
            if strange := next(((path, file.depth) for path, file in own.items() if file.depth.upper() not in Depth.__members__), None):
                return Error(Fault.of(Reason.INVALID, *strange, member="depth"))
            held = {path: file for path, file in {**told, **own}.items() if file is not None}
            best = {path for path, _ in selected(held, own, schema).values()}
            kept = {path: file for path, file in held.items() if path in best}
            if not kept:
                return Error(Fault.of(Reason.ABSENT, candidates, member="texture maps"))
            extents, fields = {path: heads[path][0] for path in kept}, {path: heads[path][1] for path in kept if heads[path][1]}
            return keyed((path, Ok(file) if path in own else upright(path, file)) for path, file in kept.items()).map(
                lambda files: cls(files=files, extents=extents, fields=fields, unmatched=tuple(path for path in candidates if path not in kept))
            )

        def sized(held: Self, /) -> Outcome[Self]:
            fields = next((texts for texts in held.fields.values() if PITCH in texts), {})
            columns, rows = held.native
            return decoded_field(fields, PITCH, Positive, None).map(lambda pitch: msgspec.structs.replace(held, size=size if size is not None or pitch is None else (columns * pitch, rows * pitch)))

        told = texture_files((path for path in candidates if path.suffix.casefold() in _suffixes()), names=names, listing=listing)
        return told.bind(lambda files: keyed((path, headed(path, file)) for path, file in files.items()).bind(partial(chosen, files))).bind(sized)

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
        target = self.native if path is None else self.extents[path]
        size = self.native if isinstance(area, Window) else self.size
        if area is None or size is None:
            return Window(0, 0, *target)
        spans = ((area.left, area.width), (area.top, area.height))
        (left, width), (top, height) = (_snapped(*span, native, meters, count) for span, native, meters, count in zip(spans, self.native, size, target, strict=True))
        return Window(left, top, width, height)

    def covered(self, area: Area | Window | None = None, /) -> tuple[float, float] | None:
        """Meters across and down of the texels an area takes."""
        window = self.window(area)
        return None if self.size is None else (window.width * self.size[0] / self.native[0], window.height * self.size[1] / self.native[1])

    def cut(self, areas: Mapping[Path, Area | Window], /, *, texels: int | None = None) -> Outcome[tuple[Self, ...]]:
        """Cuts one area out of every file into each folder, at native density or at most `texels` on the longer side, never enlarged.

        An area in meters takes the nearest texels, and a window names those of the least detailed file.
        Files are read once each and keep their name, pixel type and metadata. Those that would take one name in a folder are numbered.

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
            return {**self.fields.get(path, {}), **placed, **{name: "clamp" for name, held, whole in edges if held < whole}}

        def ending(path: Path, /) -> str:
            """Picks the format that holds the pixels of a file as they are."""
            header = OpenImageIO.ImageBuf(str(path), 0, 0, straight).spec()
            coded = header.format.basetype in {OpenImageIO.UINT8, OpenImageIO.UINT16} and header.nchannels <= 4
            return ".png" if coded else ".exr" if header.format.basetype in {OpenImageIO.HALF, OpenImageIO.FLOAT} and path.suffix.casefold() == ".exr" else ".tif"

        stems = {path.stem.casefold() for path in self.files}
        titles = {
            path: f"{path.stem}{mark}{suffix}"
            for (stem, suffix), alike in grouped(((path.stem.casefold(), ending(path)), path) for path in self.files).items()
            for path, mark in zip(alike, ("",) if len(alike) == 1 else (f".{number}" for number in count(1) if f"{stem}.{number}" not in stems), strict=False)
        }

        def pieces(path: Path, /) -> Outcome[tuple[tuple[Path, _Head], ...]]:
            image = OpenImageIO.ImageBuf(str(path), 0, 0, straight)

            def piece(folder: Path, area: Area | Window, /) -> Outcome[tuple[Path, _Head]]:
                part, target = _part(image, self.window(area, path), texels), folder / titles[path]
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
            Planes of one shape by the property the files name, a lane that none holds at the value of an untouched surface. How clear a color is lies in its fourth lane.
        """
        return listed(listing).bind(lambda held: self._lanes(area, texels, held).map(lambda read: _planes(read[0], held)))

    def relief(self, area: Area | Window | None = None, /, *, texels: int = 2048, listing: Listing | None = None) -> Outcome[HeightRange]:
        """Measures what the height map stands for on an area, from what its file states or the slopes of the normal map over the same meters."""
        span = self.covered(area)
        return listed(listing).bind(lambda held: self._lanes(area, texels, held).map(lambda read: _measured(*read, span, held)))

    def maps(
        self, area: Area | Window | None = None, /, *, depth: float | None = None, agreement: float = 0.5, white_luminance: float = 203.0, listing: Listing | None = None
    ) -> Outcome[MaterialMaps]:
        """States the set as surface properties, which every bake, tile and texture set reads.

        - `depth`: Meters the full range of the height map stands for. Left out, the file states it, or the normal map decides, and heights that agree with it less than `agreement` stay out
        - `white_luminance`: Luminance in cd/m² of a white emission texel where the set states none

        Returns:
            Properties at the density of the least detailed file, on the UV layer the set states or on none. An area of it repeats along no edge it was cut at.
        """
        span, part = self.covered(area), self.window(area)
        fields = {name: value for texts in reversed(tuple(self.fields.values())) for name, value in texts.items() if name != PITCH or self.size is None}

        def raised(lanes: dict[Lane, Plane], ranges: Mapping[Lane, Levels | None], held: Listing, /) -> dict[Lane, Plane]:
            """States heights in meters, or leaves them out where nothing tells how far they rise."""
            stated = ranges.get(height := Lane("height"))
            if height not in lanes or (stated is not None and depth is None):
                return lanes
            found = _measured(lanes, ranges, span, held)
            meters = depth if depth is not None else found.depth if (found.agreement or 0.0) >= agreement else 0.0
            rise = {height: meters * ((stated or Levels()).coded(lanes[height]) - found.level)} if meters > 0.0 else {}
            return {lane: plane for lane, plane in lanes.items() if lane != height} | rise

        def formed(maps: MaterialMaps, apart: Mapping[str, float], white: float, /) -> Outcome[MaterialMaps]:
            held = maps.listing
            whole = {Lane(name, index).address(held): plane[..., index] for name, plane in maps.values.items() if not held.channels[name].derived for index in range(plane.shape[-1])}
            lanes = ((Lane.of(address), value) for address, value in apart.items())
            known = whole | {lane.address(held): numpy.full((1, 1), value, numpy.float32) for lane, value in lanes if lane.fits(held) and not held.channels[lane.name].derived}

            def placed(read: tuple[dict[Lane, Plane], dict[Lane, Levels | None]], /) -> MaterialMaps:
                surface = recovered(raised(*read, held), read[1], known, white, held)
                values = MaterialMaps.of(held, surface.items()).values
                return msgspec.structs.replace(maps, values=values, pitch=self.texel if self.size is not None else maps.pitch, repeats=part.repeats(self.native[::-1], maps.repeats))

            return self._lanes(area, None, held).map(placed)

        description = listed(listing).bind(lambda held: MaterialMaps(held, {}, part.shape()).described(fields))
        apart = decoded_field(fields, COMPONENTS, dict[Annotated[str, msgspec.Meta(pattern=r"^\w+\.\d$")], SingleFloat], {})
        white = decoded_field(fields, BRIGHTNESS, Annotated[float, msgspec.Meta(ge=0.0, le=float(numpy.finfo(numpy.float32).max))], white_luminance)
        return combined(description, apart, white).bind(formed)

    def _lanes(self, area: Area | Window | None, texels: int | None, listing: Listing, /) -> Outcome[tuple[dict[Lane, Plane], dict[Lane, Levels | None]]]:
        """Reads the best channel of each component. A color told by its name can be gray, and its spare channel says how clear it is.

        Returns:
            Planes by lane, and for each lane of a file that declares its layout the range stated there.
        """
        shape = self.window(area).fitted(texels)
        own = {path for path, texts in self.fields.items() if LAYOUT in texts and _layout(texts[LAYOUT]) == self.files[path]}
        winners = selected(self.files, own, listing)
        best = grouped(winners.values())
        implicit = Lane("color", 3) not in winners and Lane("geometry_opacity").address(listing) not in winners
        declared = ((path, self.files[path].lanes[index]) for path, places in best.items() if path in own for index in places)

        def read(ranges: Mapping[Lane, Levels | None], path: Path, places: tuple[int, ...], /) -> Outcome[dict[Lane, Plane]]:
            file, told = self.files[path], path not in own

            def split(pixels: Plane, /) -> dict[Lane, Plane]:
                spread = pixels[..., (0, 0, 0, *range(1, pixels.shape[-1]))] if told and file.color and pixels.shape[-1] < 3 else pixels
                clear = {Lane("color", 3): spread[..., 3]} if implicit and told and (len(file.lanes), spread.shape[-1]) == (3, 4) and file.holds("base_color") else {}
                lanes = ((index, file.lanes[index]) for index in places if index < spread.shape[-1])
                return clear | {lane.address(): lane.levels(ranges.get(lane.address()) or lane.bounds(listing) or Levels()).valued(spread[..., index]) for index, lane in lanes}

            fitted = read_plane(path, color=file.color, window=self.window(area, path) if area is not None else None).bind(lambda pixels: _fitted(pixels, shape))
            return fitted.map(split)

        def joined(ranges: dict[Lane, Levels | None], /) -> Outcome[tuple[dict[Lane, Plane], dict[Lane, Levels | None]]]:
            return completed(starmap(partial(read, ranges), best.items())).map(lambda rows: ({lane: plane for row in rows for lane, plane in row.items()}, ranges))

        return keyed(
            (lane.address(), decoded_field(self.fields[path], lane.field, tuple[SingleFloat, SingleFloat], None).map(lambda bounds: Levels(*bounds) if bounds is not None else None))
            for path, lane in declared
        ).bind(joined)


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
    leads = grouped((_text(name[:end]), name[end].casefold()) for name in spelled.values() for end in range(1, len(name)) if name[end][0].isalpha())

    def parted(name: tuple[str, ...], end: int, /) -> bool:
        """Whether other files share the first words of a name and go on from there with another."""
        following = name[end].casefold() if end < len(name) else ""
        return (not following or following[0].isalpha()) and any(word != following for word in leads.get(_text(name[:end]), ()))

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
        slopes = _slopes(dict(enumerate(numpy.moveaxis(2.0 * pixels - 1.0, -1, 0))))
        first, second = numpy.gradient(slopes[0], axis=0), numpy.gradient(slopes[1], axis=1)
        spread = float(numpy.sqrt((first**2).mean() * (second**2).mean()))
        return file.settled(turned=float((first * second).mean()) < -0.02 * spread)

    def coarse(pixels: Plane, /) -> Outcome[Plane]:
        whole = pixels[..., :3] if min(pixels.shape[:2]) > 1 else pixels[..., :3].repeat(2, axis=0).repeat(2, axis=1)
        rows, columns = (max(2, size // max(1, max(whole.shape[:2]) // 512)) for size in whole.shape[:2])
        return _fitted(whole, (rows, columns))

    return read_plane(path, color=False).bind(coarse).map(seen) if file.assumed else Ok(file)


def selected[K](files: Mapping[K, TextureFile], own: Container[K], listing: Listing | None = None, /) -> dict[Lane, tuple[K, int]]:
    """Chooses among channels that hold the same component.

    Layouts files declare in their `own` text come first, by most bits, then numbers over display colors, channels that run the usual way,
    suffix and place. Of files told by their names, one whose channels all run the usual way comes first, then heights before bumps.

    Returns:
        File and channel by component.
    """

    def rank(place: tuple[K, int], /) -> tuple[int | str, ...]:
        file, index = files[place[0]], place[1]
        if place[0] in own:
            return False, -Depth[file.depth.upper()].bits, file.color and index < 3, file.lanes[index].inverted, file.suffix, index
        return True, any(lane.inverted for lane in file.lanes), file.suffix == "bump"

    places = ((key, index) for key, file in files.items() for index, lane in enumerate(file.lanes) if lane.fits(listing))
    ranked = sorted(places, key=rank)
    return {files[key].lanes[index].address(listing): (key, index) for key, index in reversed(ranked)}


@lru_cache
def _layout(text: str, /) -> TextureFile | None:
    """Reads a declared layout, leaving the filename to describe a file with malformed addresses."""
    try:
        file = msgspec.json.decode(text, type=TextureFile)
        lanes = file.lanes
    except (msgspec.DecodeError, ValueError):
        return None
    return file if lanes else None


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


# --- [WINDOWS]


def _snapped(start: float, extent: float, texels: int, meters: float, target: int, /) -> tuple[int, int]:
    """First texel and count nearest to a length, kept inside the raster."""
    count = max(1, min(texels, round(texels * extent / meters)))
    first = min(max(round(start / meters * texels), 0), texels - count)
    width = max(1, round(count * target / texels))
    return min(target - width, round(first * target / texels)), width


def _part(image: OpenImageIO.ImageBuf, window: Window, texels: int | None, /) -> OpenImageIO.ImageBuf:
    """Cuts a window out of a picture, at most `texels` on its longer side."""
    left, top = image.spec().x + window.left, image.spec().y + window.top
    part = OpenImageIO.ImageBufAlgo.cut(image, OpenImageIO.ROI(left, left + window.width, top, top + window.height))
    rows, columns = window.fitted(texels)
    return part if (rows, columns) == window.shape() else OpenImageIO.ImageBufAlgo.resize(part, roi=OpenImageIO.ROI(0, columns, 0, rows))


# --- [PLANES]


def read_plane(path: Path, /, *, color: bool, page: int = 0, layer: str = "", window: Window | None = None) -> Outcome[Plane]:
    """Reads a page or named layer, optionally one window, as linear Rec.709 color or as stored values."""
    config = color_config()

    def part(file: Multilayer) -> Outcome[int]:
        return present(path, layer, next((held.part for held in file.layers if held.title == layer), None))

    def read(index: int) -> Outcome[Plane]:
        area = None if window is None else msgspec.structs.astuple(window)
        result = read_file(path, config, subimage=index, straight=color, colorspace=None if color else PyOpenColorIO.ROLE_DATA, window=area)
        return (result.bind(lambda image: image.converted(config, "lin_rec709", straight=True)) if color else result).map(lambda image: image.pixels)

    if path.suffix.lower() in {".pdf", ".ai"}:
        try:
            with pypdfium2.PdfDocument(path) as document:
                bitmap = document[page].render(rev_byteorder=True)
                values = bitmap.to_numpy()
                plane = numpy.divide(values if window is None else values[window.texels()], 255, dtype=numpy.float32)
        except (OSError, IndexError, pypdfium2.PdfiumError) as error:
            return Error(Fault.of(Reason.UNREADABLE, path, error))
        return space_processor(config, "srgb_tx", "lin_rec709").map(lambda cpu: applied(cpu, plane, straight=True)) if color else Ok(plane)
    return Multilayer.read(path).bind(part).bind(read) if layer else read(page)


@cache
def color_config() -> PyOpenColorIO.Config:
    """Color spaces files are read and written in."""
    return PyOpenColorIO.Config.CreateFromBuiltinConfig("cg-config-latest")


def inverted(name: str, held: Mapping[int, Plane], component: Callable[[str, int], Plane], listing: Listing, /) -> dict[Lane, Plane]:
    """Finds the stored components that lanes of a derived property tell beside what `component` answers for the others."""
    channel, target = listing.channels[name], STORED[name]
    match channel.transform, held:
        case Transform.DIRECTION_UP, _:
            return {Lane(target, index): rise for index, rise in _slopes(held).items()}
        case Transform.AXIS, {0: strength, 1: angle}:
            narrow = (1.0 - strength) ** 2
            length = (1.0 - narrow) / (1.0 + narrow)
            return {Lane(target): length * numpy.cos(2.0 * angle), Lane(target, 1): -length * numpy.sin(2.0 * angle)}
        case Transform.AXIS, _:
            return {}
        case _ if channel.color:
            bands, inside = {index: plane for index, plane in held.items() if index < 3}, component("haze", 3) * component("haze_within", 0)
            bodies = {Lane(target, index): plane / numpy.maximum(1.0 - inside + inside * component("haze", index), 0.001) for index, plane in bands.items()}
            whole = dict.fromkeys((Lane(target, 3), Lane("conductor_weight")), numpy.ones((1, 1), numpy.float32)) if bands else {}
            return bodies | {Lane("conductor", index): plane for index, plane in bands.items()} | whole | ({Lane("geometry_opacity"): held[3]} if 3 in held else {})
        case _:
            return {Lane(target): numpy.maximum(held[0] ** 4 - component(listing.sources[name][-1], 0), 0.0) ** 0.25}


def recovered(samples: Mapping[Lane, Plane], own: Container[Lane], known: Mapping[Lane, Plane], brightness: float, listing: Listing, /) -> dict[str, Plane]:
    """Joins what a set tells of a surface: a sample before a constant `known`, and either before what a property that follows from several tells.

    One color stands for body and metal, and the one height a file declares for the outermost surface too. A layer's color that no file declares
    weighs what its strongest band holds where nothing states the weight, as of a sheen or a glow the surface can lack.

    Returns:
        Stored properties by the names files use.
    """
    channels, zero = listing.channels, numpy.zeros((1, 1), numpy.float32)
    direct = {lane.address(listing): plane for lane, plane in samples.items() if not channels[lane.name].derived}
    stated, declared = {**known, **direct}, {lane.address(listing).name for lane in samples if lane in own}
    layers = {name for name, channel in listing.stored.items() if channel.color and channel.lanes == 4 and channel.unformed[3] == 0.0 and Lane(name, 3) not in stated}
    strongest = {name: numpy.maximum.reduce(bands) for name, bands in grouped((lane.name, plane) for lane, plane in direct.items() if lane.name in layers - declared).items()}
    weights = {Lane(name, 3): plane * numpy.float32(brightness if name == "emission_color" else 1.0) for name, plane in strongest.items()}
    tints = {lane: numpy.divide(plane, strongest[lane.name], out=numpy.ones_like(plane), where=strongest[lane.name] > 0.0) for lane, plane in direct.items() if lane.name in strongest}
    white = {Lane("emission_color", 3): numpy.full((1, 1), brightness, numpy.float32)} if "emission_color" in declared else {}
    outer = {Lane("coat_height"): direct[Lane("height")]} if "height" in declared else {}

    def component(name: str, index: int, /) -> Plane:
        """What a set states of a component, else its value on an untouched surface."""
        return stated.get(Lane(name, index), zero + numpy.float32(channels[name].unformed[index]))

    derived = grouped((lane.name, (lane.index, plane)) for lane, plane in samples.items() if channels[lane.name].derived)
    along = {name: {1: zero} for name in derived if channels[name].transform is Transform.AXIS and Lane(name) not in own}
    told = (inverted(name, along.get(name, {}) | dict(derived[name]), component, listing) for name in channels if name in derived)
    return _planes({**dict(chain.from_iterable(rows.items() for rows in told)), **white, **outer, **stated, **weights, **tints}, listing)


def _fitted(values: Plane, shape: tuple[int, int], /) -> Outcome[Plane]:
    """Averages a plane down to rows and columns, or blends between its pixels where it has fewer."""
    rows, columns = values.shape[:2]
    if (rows, columns) == shape:
        return Ok(values)
    held = numpy.ascontiguousarray(values)
    if rows >= shape[0] and columns >= shape[1]:
        return reduced(held, (0.0, 0.0, columns, rows), (shape[1], shape[0]))
    larger = OpenImageIO.ImageBufAlgo.resize(OpenImageIO.ImageBuf(held), "triangle", roi=OpenImageIO.ROI(0, shape[1], 0, shape[0]))
    return pixels(larger).map(lambda plane: plane.reshape(*shape, -1))


def _planes(lanes: Mapping[Lane, Plane], listing: Listing, /) -> dict[str, Plane]:
    """Joins lanes by property, one that none states at the value of an untouched surface and directions one long."""

    def whole(channel: Channel, held: Mapping[int, Plane], /) -> Plane:
        direction = channel.transform is Transform.DIRECTION_UP
        defaults = (0.0,) * (3 if 2 in held else 2) if direction else channel.unformed
        shape = numpy.broadcast_shapes(*(plane.shape for plane in held.values()))
        values = [numpy.broadcast_to(held.get(index, numpy.float32(value)), shape) for index, value in enumerate(defaults)]
        plane = numpy.stack(values, axis=-1, dtype=numpy.float32)
        return _unit(plane) if direction else plane

    groups = grouped((lane.name, (lane.index, plane)) for lane, plane in lanes.items())
    return {name: whole(listing.channels[name], dict(entries)) for name, entries in groups.items()}


def _unit(directions: Plane, /) -> Plane:
    """Makes directions one long, finding the third component of those that state two."""
    sideways = directions[..., :2]
    outward = directions[..., 2:3] if directions.shape[-1] > 2 else numpy.sqrt(numpy.maximum(1.0 - (sideways**2).sum(axis=-1, keepdims=True), 0.0))
    normal = numpy.concatenate((sideways, outward), axis=-1)
    return unit_vectors(normal, minimum=float(numpy.finfo(numpy.float32).tiny))


def _slopes(normal: Mapping[int, Plane], /) -> dict[int, Plane]:
    """Rise to the right and down of a surface that faces some way, y up, none where the lanes held leave open how far that points out."""
    sideways = {index: sign * normal[index] for index, sign in ((0, -1.0), (1, 1.0)) if index in normal}
    flat = numpy.sqrt(numpy.maximum(1.0 - sideways[0] ** 2 - sideways[1] ** 2, 0.0)) if len(sideways) == 2 else numpy.inf
    outward = numpy.maximum(numpy.where(normal[2] > 0.0, normal[2], flat) if 2 in normal else flat, 0.05)
    return {index: side / outward for index, side in sideways.items()} if 2 in normal or len(sideways) == 2 else {}


def _measured(lanes: Mapping[Lane, Plane], ranges: Mapping[Lane, Levels | None], span: tuple[float, float] | None, listing: Listing, /) -> HeightRange:
    """Measures the heights of an area against the range a file states for them, or else against the normals there."""
    heights, stated, normal = lanes.get(height := Lane("height")), ranges.get(height), {lane: plane for lane, plane in lanes.items() if lane.name == "geometry_normal"}
    if heights is None:
        return HeightRange(depth=0.0, level=1.0)
    level = float(numpy.percentile((stated or Levels()).coded(heights), 99.8))
    if stated is not None:
        return HeightRange(depth=stated.white - stated.black, level=level)
    rows, columns = heights.shape
    side = min(rows, columns)
    if span is None or side < 2 or not {Lane("geometry_normal", 0), Lane("geometry_normal", 1)} <= normal.keys():
        return HeightRange(depth=0.0, level=level)
    facing = _planes(normal, listing)["geometry_normal"][:side, :side, :2]
    depth, agreement = relief(heights[:side, :side], 0.5 * facing + 0.5, side * span[0] / columns)
    return HeightRange(depth=max(depth, 0.0), level=level, agreement=agreement)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Area", "HeightRange", "TextureFile", "TextureSet", "read_plane", "texture_files", "upright"]
