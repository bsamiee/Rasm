"""Materials found by the words people use for them, by a picture or by colors, those of a library beside a person's own, and how pictures look in the few numbers that takes."""

from collections.abc import Generator, Iterable, Mapping
import ctypes
from enum import auto, StrEnum
from functools import cached_property, partial
from itertools import batched
import math
from pathlib import Path
from typing import Annotated, Final, Self

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.bindings.library import Handle
from rasm.bindings.listing import installed
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, BT709_XYZ_TO_RGB, oklab_to_xyz, xyz_to_oklab
from rasm.rasters.files.buffers import applied, premultiplied, reduced, rgba, srgb_curve, unassociated
from rasm.rasters.files.images import opened, read_display
from rasm.records.faults import combined, Fault, keyed, Outcome, Reason
from rasm.records.fields import NonNegative, Unit
from rasm.records.files import RecordFile
from rasm.records.progress import continued
from rasm.textures.materials.designs import Design
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.listing import Plane, Preset, Role, Stage, stated
from rasm.textures.materials.maps import COVERAGE, MaterialMaps
from rasm.textures.materials.programs import Tile
from rasm.textures.materials.texture_sets import read_plane
from rasm.textures.photographs import SurfacePart

# --- [VALUES] ---------------------------------------------------------------------------

_SHORTER: Final = 256
"""Pixels a picture is averaged down to along its shorter side, as patterns are measured from 4 to 128 pixels across."""

# --- [TYPES] ----------------------------------------------------------------------------

# --- [PICTURES]


class Appearance(msgspec.Struct, frozen=True):
    """How a picture looks, which a tool can keep beside the picture and compare without it.

    - `colors`: Lightness, green to red and blue to yellow in Oklab, then the share of the picture near that color, one color after another by falling share
    - `octaves`: Statistics of the pattern at each size, from the finest up. Empty for colors stated without a picture
    - `finest`: Wavelength of the first size as a share of the width
    - `width`: Meters the picture spans, 0 where nobody knows
    """

    colors: tuple[float, ...]
    octaves: tuple[float, ...] = ()
    finest: float = 1.0
    width: float = 0.0

    @classmethod
    def of(cls, library: MaterialLibrary, picture: Path | Plane, /, *, part: SurfacePart | None = None, width: float | None = None) -> Outcome[Self]:
        """Measures a photograph or any other picture.

        Args:
            library: Library whose looks it is compared with, on a machine that can form no material too.
            picture: Image file, read upright in the colors its profile states, or rows of pixels from the top in linear Rec.709. A lane after the color says how far a pixel counts, 0 for one to leave out, as does what is transparent in a file.
            part: What of an image file is the surface, all of it by default.
            width: Meters it spans, or that part of it, which lets a search tell a large pattern from a small one.

        Returns:
            Its appearance, or a fault for a file that cannot be read or a picture without a pixel that counts.
        """
        native = library.native

        def measured(weighed: Plane, /) -> Outcome[Self]:
            pixels, structure, (rows, columns, _) = unassociated(rgba(weighed)), native.records.types.structure, weighed.shape
            held, texels = structure("imaging_appearance_measurement")(), pixels.ctypes.data_as(ctypes.POINTER(structure("packed_float4")))
            answer = native.call("material_appearance_measure", "picture", texels, columns, rows, 0.0 if width is None else width, held)
            return answer.map(lambda _: cls(_lanes(held.colors, held.color_count), _lanes(held.octaves, held.octave_count), held.finest, held.width))

        if isinstance(picture, Path):
            return _photographed(picture, part).bind(measured)
        if picture.ndim != 3 or not picture.size:
            return Error(Fault.of(Reason.OUTSIDE, "picture", picture.shape, member="rows and columns of colors"))
        return _averaged(premultiplied(rgba(numpy.asarray(picture, numpy.float32), alpha_channel=1 if picture.shape[-1] == 2 else None))).bind(measured)

    @classmethod
    def of_colors(cls, colors: Mapping[tuple[float, float, float], float], /) -> Self:
        """States colors in linear Rec.709 without a picture, each with how much of a material it covers beside the others."""
        held = sorted(colors.items(), key=lambda row: row[1], reverse=True)
        lab = xyz_to_oklab(numpy.array([color for color, _ in held], numpy.float64) @ BT709_RGB_TO_XYZ.T)
        shares = numpy.array([share for _, share in held], numpy.float64)
        return cls(tuple(numpy.column_stack((lab, shares / shares.sum())).ravel().tolist()))

    @property
    def palette(self) -> tuple[tuple[float, ...], ...]:
        """Its colors one by one, each with its lightness, green to red, blue to yellow and share."""
        return tuple(batched(self.colors, 4, strict=True))

    @property
    def shares(self) -> Mapping[tuple[float, float, float], float]:
        """Its colors in linear Rec.709, each with how much of the picture it covers, as `of_colors` takes them."""
        held = numpy.array(self.palette, numpy.float64).reshape(-1, 4)
        light = numpy.maximum(oklab_to_xyz(held[:, :3]) @ BT709_XYZ_TO_RGB.T, 0.0)
        return {(red, green, blue): share for (red, green, blue), share in zip(light.tolist(), held[:, 3].tolist(), strict=True)}


# --- [DIFFERENCES]


class TextureDifference(msgspec.Struct, frozen=True, kw_only=True):
    """How far the pattern of one picture lies from that of another.

    - `distance`: 0 for the same pattern, 1 for two unrelated materials
    - `coarseness`: Size of the second pattern over the first, `None` unless both widths are known
    - `width`: Meters the first picture spans if its pattern is as large as the second, `None` unless the width of the second alone is known
    - `turn`: Radians that bring the first pattern onto the second
    - `contrast`, `chroma`: Contrast and variation of color of the second over the first
    - `edges`: Difference in how sharp and how one-sided the marks are
    - `direction`: Difference in how the patterns run after the turn
    - `regularity`: Above 0 where the second repeats more evenly
    """

    distance: float
    coarseness: float | None
    width: float | None
    turn: float
    contrast: float
    chroma: float
    edges: float
    direction: float
    regularity: float


class Difference(msgspec.Struct, frozen=True, kw_only=True):
    """How far the look of one picture lies from that of another.

    - `distance`: Color and texture together, 0 for the same look and 1 for two unrelated materials
    - `color`: The same for the colors alone
    - `light`: Light taken to fall on the second picture over that on the first, in stops for long, medium and short waves
    - `pairs`: Colors that went together by falling share, each as its place in the first palette, its place in the second and the share
    - `texture`: `None` where either has no pattern
    """

    distance: float
    color: float
    light: tuple[float, float, float]
    pairs: tuple[tuple[int, int, float], ...]
    texture: TextureDifference | None


class Comparison(msgspec.Struct, frozen=True, kw_only=True):
    """What counts when pictures are compared.

    - `color`, `texture`: Weight of each. Colors stated without a picture are compared by color alone
    - `stops`: Usual difference of exposure between two pictures, 0 to take colors as they stand
    - `tint`: Usual difference of tint between their lamps, 0 for lamps of one color
    - `unmatched`: Share of each picture that may go without a match, as mortar or a window. Left out, half where a single color is asked for and else nothing
    - `upright`: Whether a pattern that runs another way is another pattern
    """

    color: NonNegative = 1.0
    texture: NonNegative = 2.0
    stops: Annotated[float, msgspec.Meta(ge=0.0, le=8.0)] = 1.0
    tint: Unit = 0.15
    unmatched: Annotated[float, msgspec.Meta(ge=0.0, le=0.9)] | None = None
    upright: bool = False

    def likeness(self, library: MaterialLibrary, picture: Appearance, /) -> Outcome[ctypes.Structure]:
        """States a picture to look like with what counts, as a search ranks by it."""
        usual = 0.5 if len(picture.palette) == 1 and not picture.octaves else 0.0
        counted = {"stops": self.stops, "tint": self.tint, "unmatched": usual if self.unmatched is None else self.unmatched, "turning": 0 if self.upright else 1}
        record = library.native.records.record
        return _recorded(library, picture).bind(lambda held: record("material_likeness", {"picture": held, "comparison": counted, "color": self.color, "texture": self.texture}))

    def difference(self, library: MaterialLibrary, first: Appearance, second: Appearance, /) -> Outcome[Difference]:
        """Tells how far the second picture lies from the first."""
        records = combined(self.likeness(library, first), _recorded(library, second))
        return records.map(lambda asked, other: self._told(asked.picture, other, library.native.read("material_appearance_compare", asked.picture, other, asked.comparison)))

    def _told(self, first: ctypes.Structure, second: ctypes.Structure, found: ctypes.Structure, /) -> Difference:
        color, texture, size = found.color, found.texture, 2.0**found.texture.octaves
        weight, shares = self.texture if first.octave_count else 0.0, numpy.frombuffer(color.matches, numpy.float32)
        apart = self.color * color.distance + weight * (texture.distance if texture.compared else 1.0)
        pattern = TextureDifference(
            coarseness=size if first.width and second.width else None,
            width=size if second.width and not first.width else None,
            contrast=2.0**texture.contrast,
            chroma=2.0**texture.chroma,
            **{name: getattr(texture, name) for name in ("distance", "turn", "edges", "direction", "regularity")},
        )
        return Difference(
            distance=apart / (self.color + weight) if self.color + weight else math.inf,
            color=color.distance,
            light=(color.light.x, color.light.y, color.light.z),
            pairs=tuple((*divmod(at, len(second.colors)), float(shares[at])) for at in numpy.argsort(-shares, kind="stable").tolist() if shares[at] > 0.0),
            texture=pattern if texture.compared else None,
        )


# --- [MATERIALS]


class Look(msgspec.Struct, frozen=True, eq=False):
    """What a material shows once it is formed.

    - `appearance`: What a search compares, with its colors
    - `picture`: Its color over one repeat, or over a part of a material that never repeats, as an image file or as rows from the top in linear Rec.709, associated with a fourth lane for coverage
    - `extent`: Meters it spans across and down, 0 where nobody knows
    """

    appearance: Appearance
    picture: Path | Plane
    extent: tuple[float, float]

    @classmethod
    def of(cls, design: Design, /, *, texels: int = 256) -> Generator[float, None, Outcome[Self]]:
        """Forms one repeat of a design and measures it, as the looks of a library are.

        Returns:
            What the design shows, or a fault on a machine that cannot form it.

        Yields:
            Share done.
        """

        def measured(maps: MaterialMaps, /) -> Outcome[Self]:
            (rows, columns), pitch = maps.extent, maps.pitch or 0.0
            lanes = (numpy.broadcast_to(plane, (rows, columns, plane.shape[-1])) for plane in (maps["base_color"], maps[COVERAGE]))
            picture = numpy.concatenate(tuple(lanes), axis=-1)
            return Appearance.of(design.library, picture, width=columns * pitch).map(lambda seen: cls(seen, premultiplied(picture), (columns * pitch, rows * pitch)))

        raster = design.program().bind(lambda program: program.raster(Tile(texels)))
        return (yield from continued(raster, lambda held: held.reading("base_color"))).bind(measured)

    def square(self, width: float, pixels: int, /) -> Outcome[Plane]:
        """Shows a square of the material so many meters wide in so many pixels a side, fewer where its picture holds no more, repeated where that spans less. A picture nobody knows the size of is shown whole."""

        def cut(picture: Plane, /) -> Outcome[Plane]:
            rows, columns, _ = picture.shape
            across, down = self.extent if all(self.extent) else (width, width * rows / columns)
            size = min(max(1, round(across / width * pixels)), columns), min(max(1, round(down / width * pixels)), rows)
            whole = reduced(numpy.ascontiguousarray(picture, numpy.float32), (0.0, 0.0, columns, rows), size)
            reach = tuple((count, width * count / span) for count, span in ((size[1], down), (size[0], across)))
            sides = ((numpy.arange(min(pixels, max(1, round(most)))) * max(1.0, most / pixels)).astype(numpy.intp) % count for count, most in reach)
            return whole.map(lambda held: held[numpy.ix_(*sides)])

        return (read_plane(self.picture, color=True) if isinstance(self.picture, Path) else Ok(self.picture)).bind(cut)


class SearchEntry(msgspec.Struct, frozen=True, eq=False):
    """A material of one's own to find beside those of a library.

    - `terms`: Other words it is found by, as its tags, a note or the name of its folder
    - `design`: What forms it, `None` for a material that has a name alone
    - `look`: What it shows, `None` for a material found by words alone
    - `place`: Where a person finds it, the `source` of its matches
    """

    name: str
    terms: tuple[str, ...] = ()
    design: Design | None = None
    look: Look | None = None
    place: str = ""


# --- [ANSWERS]


class AnswerKind(StrEnum):
    """Text of a match that answered a word."""

    NONE = auto()
    NAME = auto()
    LOOK = auto()
    LAYER = auto()
    CONTROL = auto()
    SOURCE = auto()
    MEANING = auto()


class Answer(msgspec.Struct, frozen=True, kw_only=True):
    """What answered one word of a search.

    - `text`: The answer as a person reads it, empty where nothing answered
    - `place`: Where it stands in the design of the match, as an edit takes it, empty for the match as a whole
    - `closeness`: 1 for the word itself, less for a longer word, another ending or a slip of the keyboard
    - `worth`: That closeness, less for a longer text and by kind from a name down to a sentence
    - `weight`: How far the word narrows the materials, 0 for one that only joins others
    """

    word: str
    kind: AnswerKind
    text: str
    place: str
    closeness: float
    worth: float
    weight: float


class Match(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """A look, a chain or a material of one's own that answers a search.

    - `text`: Its design, with every layer that answers a word, as rain laid on slate. `None` for a material that has a name alone
    - `stage`, `preset`: Stage and look it stands on
    - `chain`: Name in the listing of a whole material or history that comes with the library
    - `role`: What it does in a design, `None` for a material of one's own
    - `look`: What it shows bare, `None` where nobody measured it
    - `entry`: Material of one's own it is, `None` for those of the library
    - `width`: Meters a picture spans to show it, 0 where nothing states it
    - `score`: 1 where every word names it and it looks as asked for
    - `asked`: Picture it was compared with and what counted, `None` for a search by words alone
    """

    library: MaterialLibrary
    title: str
    text: str | None
    stage: Stage | None
    preset: Preset | None
    chain: str | None
    role: Role | None
    look: Look | None
    entry: SearchEntry | None
    source: str
    width: float
    score: float
    answers: tuple[Answer, ...]
    asked: tuple[Appearance, Comparison] | None = None

    @property
    def layer(self) -> str | None:
        """Where an edit lays it over a design, as `edited({match.layer: design})` takes it, `None` for what forms a material of its own."""
        return "weathered[]" if self.role is Role.WEAR else "formed[]" if self.role is Role.FINISH else None

    @cached_property
    def difference(self) -> Difference | None:
        """How far its look lies from the one asked for, `None` for a search by words alone or a match without a look."""
        if self.asked is None or self.look is None:
            return None
        like, comparison = self.asked
        return comparison.difference(self.library, like, self.look.appearance).to_option().to_optional()

    def design(self) -> Outcome[Design]:
        """Opens the design it stands for, or tells that it has none."""
        if self.text is None:
            return Error(Fault.of(Reason.ABSENT, self.title, member="design"))
        own = None if self.entry is None else self.entry.design
        return Design.read(self.library, self.text) if own is None else Design.read(self.library, self.text, folder=own.folder).map(lambda made: msgspec.structs.replace(made, planes=own.planes))


# --- [SEARCH]


class MaterialSearch(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """The words and looks of every preset, chain and material of one's own, gathered once for any number of searches from any thread.

    `looks` holds each by the number of its entry, 0 for those of the library, then its stage and preset, or the name of a chain and a blank.
    """

    library: MaterialLibrary
    entries: tuple[SearchEntry, ...]
    looks: Mapping[tuple[int, str, str], Look]
    handle: Handle

    @classmethod
    def of(cls, library: MaterialLibrary, entries: Iterable[SearchEntry] = (), /, *, looks: Path | None = None) -> Outcome[Self]:
        """Gathers the words of a library, on a machine that can form no material too, and those of one's own materials.

        Args:
            library: Library to search.
            entries: Materials of one's own.
            looks: File of the measured looks of the library with their pictures in a folder of the same name beside it, as `rasm-material-pictures` installs them. Left out, the library is searched by words alone.

        Returns:
            The search, or a fault for an entry or a file it cannot read.
        """
        own, native = tuple(entries), library.native
        rows = tuple({"name": entry.name, "terms": entry.terms, **({} if entry.design is None else {"text": entry.design.text})} for entry in own)
        handle = native.create("material_search_create", "search", native.handle, entries=rows, count=len(own))
        seen = {(number, "", ""): entry.look for number, entry in enumerate(own, 1) if entry.look is not None}
        return combined(handle, Ok({}) if looks is None else _looks(installed(looks))).map(lambda held, listed: cls(library=library, entries=own, looks={**listed, **seen}, handle=held))

    def find(self, text: str = "", /, *, like: Appearance | None = None, comparison: Comparison | None = None, least: float = 0.0) -> Outcome[tuple[Match, ...]]:
        """Finds what answers the words of a text by name, look, control, source or meaning, a misspelled word too, and what looks like a picture.

        Args:
            text: Words in any order. Without any, every look and entry in the order of the library.
            like: Picture or colors to look like, which weighs as much as a word that names a single material.
            comparison: What counts in how alike two pictures are, where the usual does not fit.
            least: Share of the best score a match needs to be kept.

        Returns:
            Matches, the best first and one's own first among equals, or a fault where a look is asked for and nobody measured any.
        """
        native, words, counted = self.library.native, text.encode(), comparison or Comparison()
        found = native.create("material_search_find", "search", self.handle, words, len(words), least if like is None else 0.0)
        if like is None:
            return found.map(self._matches)
        if not self.looks:
            return Error(Fault.of(Reason.ABSENT, "The library", "`rasm-material-pictures` installs them, and a search takes them as `looks`", member="pictures to compare with"))

        def ranked(matches: Handle, measured: Mapping[tuple[int, str, str], ctypes.Structure], likeness: ctypes.Structure, /) -> Outcome[Handle]:
            listed, kind = native.read("material_matches_read", matches), ctypes.POINTER(native.records.types.structure("imaging_appearance_measurement"))
            looks = (measured.get(_place(held)) for held in listed.matches[: listed.count])
            seen = (kind * listed.count)(*(None if look is None else ctypes.pointer(look) for look in looks))
            return native.create("material_matches_rank", "search", matches, seen, likeness=likeness, least=least)

        ranking = combined(found, self._measured, counted.likeness(self.library, like)).bind(ranked)
        return ranking.map(partial(self._matches, asked=(like, counted)))

    @cached_property
    def _measured(self) -> Outcome[Mapping[tuple[int, str, str], ctypes.Structure]]:
        """Every look as the record a ranking reads."""
        return keyed((place, _recorded(self.library, look.appearance)) for place, look in self.looks.items())

    def _matches(self, handle: Handle, /, asked: tuple[Appearance, Comparison] | None = None) -> tuple[Match, ...]:
        native, listing = self.library.native, self.library.listing
        found = native.read("material_matches_read", handle)
        words = tuple((word.text.decode(), word.weight) for word in found.words[: found.word_count])
        kinds = {code: AnswerKind(case) for case, code in native.records.listing.interface.cases["material_answer_kind"].items()}

        def answer(word: tuple[str, float], row: ctypes.Structure, /) -> Answer:
            return Answer(word=word[0], kind=kinds[row.kind], text=_text(row.text), place=_text(row.place), closeness=row.closeness, worth=row.worth, weight=word[1])

        def match(held: ctypes.Structure, /) -> Match:
            number, record, preset = place = _place(held)
            stage, chain, entry = listing.stages.get(record), listing.chains.get(record), self.entries[number - 1] if number else None
            return Match(
                library=self.library,
                title=_text(held.title),
                text=None if held.text is None else _text(held.text),
                stage=stage,
                preset=None if stage is None else stage.bases.get(preset),
                chain=None if chain is None else record,
                role=stage.role if stage is not None else None if chain is None else msgspec.convert(stated(chain, "role"), Role),
                look=self.looks.get(place),
                entry=entry,
                source=_text(held.source) if entry is None else entry.place,
                width=held.width,
                score=held.score,
                answers=tuple(map(answer, words, held.answers[: len(words)] if held.answers else ())),
                asked=asked,
            )

        return tuple(map(match, found.matches[: found.count]))


# --- [LOOKS]


class _Listed(msgspec.Struct, frozen=True):
    """A look as the file states it, its picture by the name it has in the folder beside the file."""

    appearance: Appearance
    picture: str
    extent: tuple[float, float]


class _Looks(msgspec.Struct, frozen=True):
    stages: Mapping[str, Mapping[str, _Listed]]
    chains: Mapping[str, _Listed]


# --- [OPERATIONS] -----------------------------------------------------------------------


def _photographed(path: Path, part: SurfacePart | None, /) -> Outcome[Plane]:
    """Averages the light of an upright picture down, or of a part of it, a file with transparency read over black and over white, as what the two differ by is what a pixel lets through."""

    def lit(ground: float, /) -> Outcome[Plane]:
        def averaged(codes: NDArray[numpy.uint8], /) -> Outcome[Plane]:
            return _averaged(codes).map(lambda held: applied(srgb_curve(PyOpenColorIO.TRANSFORM_DIR_FORWARD), numpy.divide(held, 255, dtype=numpy.float32)))

        return read_display(path, background=ground).bind(averaged)

    def weighed(codes: NDArray[numpy.uint8], /) -> Outcome[Plane]:
        lanes = numpy.divide(codes, 255, dtype=numpy.float32)
        return _averaged(premultiplied(numpy.dstack((applied(srgb_curve(PyOpenColorIO.TRANSFORM_DIR_FORWARD), lanes[..., :3]), lanes[..., 3:]))))

    if part is not None and not part.is_whole:
        return part.read(path, shorter=2 * _SHORTER).bind(weighed)
    whole = opened(path, lambda image: Ok(image.spec().alpha_channel < 0))
    return whole.bind(lambda opaque: lit(0.0) if opaque else combined(lit(0.0), lit(1.0)).map(lambda black, white: numpy.dstack((black, 1.0 - (white - black)[..., :1]))))


def _averaged[P: (numpy.uint8, numpy.float32)](plane: NDArray[P], /) -> Outcome[NDArray[P]]:
    """Averages a picture down to the few hundred pixels its patterns are measured on."""
    rows, columns, _ = plane.shape
    scale = min(1.0, _SHORTER / min(rows, columns), 3 * _SHORTER / max(rows, columns))
    return reduced(plane, (0.0, 0.0, columns, rows), (max(1, round(columns * scale)), max(1, round(rows * scale))))


def _recorded(library: MaterialLibrary, look: Appearance, /) -> Outcome[ctypes.Structure]:
    """Fills the record a comparison reads, or tells that a look holds more than one takes."""
    held = library.native.records.types.structure("imaging_appearance_measurement")()
    colors, octaves = (numpy.frombuffer(rows, numpy.float32).reshape(len(rows), -1) for rows in (held.colors, held.octaves))
    if len(look.colors) > colors.size or len(look.octaves) > octaves.size:
        return Error(Fault.of(Reason.OUTSIDE, "appearance", len(look.palette), member=f"at most {len(colors)} colors and {len(octaves)} sizes of pattern"))
    colors.flat[: len(look.colors)], octaves.flat[: len(look.octaves)] = look.colors, look.octaves
    held.color_count, held.octave_count = len(look.colors) // colors.shape[1], len(look.octaves) // octaves.shape[1]
    held.finest, held.width = look.finest, look.width
    return Ok(held)


def _lanes(rows: "ctypes.Array[ctypes.Structure]", count: int, /) -> tuple[float, ...]:
    """Numbers of the first records of an array, one record after another."""
    return tuple(numpy.frombuffer(rows, numpy.float32).reshape(len(rows), -1)[:count].ravel().tolist())


def _looks(path: Path, /) -> Outcome[Mapping[tuple[int, str, str], Look]]:
    """Reads the looks of a library by where `MaterialSearch` holds them."""
    folder, file = path.with_suffix(""), RecordFile(path=path, decoder=msgspec.json.Decoder(_Looks))

    def placed(held: _Looks, /) -> Mapping[tuple[int, str, str], Look]:
        groups = (*held.stages.items(), *((name, {"": look}) for name, look in held.chains.items()))
        return {(0, stage, name): Look(look.appearance, folder / look.picture, look.extent) for stage, group in groups for name, look in group.items()}

    return file.read().map(placed)


def _place(match: ctypes.Structure, /) -> tuple[int, str, str]:
    """Finds where `MaterialSearch` holds the look of a native match."""
    return match.entry, _text(match.record), _text(match.preset)


def _text(held: bytes | None, /) -> str:
    return "" if held is None else held.decode()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["AnswerKind", "Appearance", "Comparison", "Look", "Match", "MaterialSearch", "SearchEntry"]
