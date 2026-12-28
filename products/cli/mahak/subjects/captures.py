"""Pictures of one thing: what a manifest, a person, a file name and the file itself say of each, laid over each other and read once into the frames a study stands beside others, and the display codes a frame shows."""

from collections.abc import Callable, Iterable, Mapping
import copy
from difflib import get_close_matches
from functools import cache, partial, reduce
from pathlib import Path
import re
from typing import Annotated, Final, override

from cyclopts.types import PositiveFloat
from expression import Error, Ok
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.sources import Evidence, Lookup, Place, Provenance, Route, Subject
from rasm.mahak.views.frames import Conditions, Factor, Frame, requested, Ruler, Side, STANDARD, taken_in
from rasm.mahak.views.lights import Light, spoken, Standpoint
from rasm.mahak.views.shots import Channel, View
from rasm.rasters.analysis.metering import card_white
from rasm.rasters.files.clips import Clip, Part, read_parts
from rasm.rasters.files.exif import Photograph
from rasm.rasters.files.formats import Format
from rasm.rasters.files.photos import developed, distinct, metered, SUFFIXES
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, Reason
from rasm.records.fields import Name, Positive, Unit
from rasm.records.hashes import content_hash, ContentHash, file_hash
from rasm.records.names import counted, numbered
from rasm.records.structs import layered

# --- [TYPES] ----------------------------------------------------------------------------

type Codes = NDArray[numpy.uint8]

# --- [MANIFESTS]


class Card(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """A patch of known reflectance in a picture, by its left, top, width and height in pixels, in a `file` of its own where it was taken apart in the same light."""

    bounds: tuple[int, int, Annotated[int, msgspec.Meta(ge=1)], Annotated[int, msgspec.Meta(ge=1)]]
    reflectance: Unit = 0.18
    file: str = ""

    def white(self, path: Path, /) -> Outcome[tuple[float, float, float] | None]:
        """Reads the linear Rec.709 a white surface shows in its light in a picture, or nothing where it is clipped or black."""
        part = Part(path=path, region=self.bounds, size=self.bounds[2:])
        return read_parts((part,), lambda _, codes: Ok(card_white(codes, self.reflectance)), clip=clip_of).map(lambda held: held[0])


class Capture(Conditions, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """All that is said of a still, a clip or one numbered frame, by whoever says it, or of every picture a pattern names.

    A `specimen` of `*` names a piece for each file. `place` counts the places of one thing. Pictures of one view in one
    light that state none are counted in their order. `card` is a patch of known reflectance in it, `closes` the meters
    a clip that comes nearer spans at its end and `provenance` its origin.
    """

    file: Name = "*"
    place: int | None = None
    card: Card | None = None
    closes: Positive | None = None
    provenance: Provenance = Provenance()


class ListedShot(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """One picture a producer is to take: the entry its manifest takes, the columns and rows to take it at and the seconds a clip lasts."""

    capture: Capture
    pixels: tuple[int, int]
    seconds: float | None = None

    @override
    def __str__(self) -> str:
        columns, rows = self.pixels
        lengths = (f"{seconds:g} s long" for seconds in (self.seconds,) if seconds is not None)
        return f"{self.capture.file}: {', '.join((f'{columns} by {rows} px', *Frame.of(Side.CANDIDATE, self.capture, self.pixels).amounts, *lengths))}"


class Reading(msgspec.Struct, frozen=True, kw_only=True):
    """What one file shows: its capture with what its header adds, a frame for each picture, and the stops a camera set it apart by in a row of exposures."""

    capture: Capture
    frames: tuple[Frame, ...]
    bias: float | None = None


# --- [VALUES] ---------------------------------------------------------------------------

MANIFEST: Final = "captures.json"
STILLS: Final = frozenset(suffix for row in Format.readable() for suffix in row.suffixes) - Clip.suffixes - SUFFIXES
UNITS: Final[Mapping[str, float]] = {"": 1.0, "m": 1.0, "cm": 0.01, "mm": 0.001, "in": 0.0254}
WORDS: Final[Mapping[str, Capture]] = {
    **{str(route): Capture(provenance=Provenance(route=route)) for route in (Route.PHOTOGRAPH, Route.SCAN, Route.RENDER)},
    **{str(light): Capture(light=light) for light in Light},
    **{str(view): Capture(view=view) for view in View},
    **{str(channel): Capture(channel=channel) for channel in Channel},
    "pieces": Capture(specimen="*"),
}

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [WORDS]


def shots(medium: Medium, /, *, thickness: PositiveFloat | None = None) -> tuple[ListedShot, ...]:
    """Print every picture a complete grade of a medium needs, each as the entry a capture manifest takes.

    Args:
        medium: What the pictures are graded as.
        thickness: Meters light from behind crosses in the substance, which adds its views in that light.

    Returns:
        One entry for each still and each clip, its file named for what it shows.
    """

    def listed(frame: Frame, /) -> ListedShot:
        silent = {*frame.unknown, "index", "time", "slope", "slowdown"}
        held = {name: value for name in Capture.__struct_fields__ if name not in silent and (value := getattr(frame, name, None)) is not None}
        file = f"{copy.replace(frame, rate=0.0).match}.{'mov' if frame.moving else 'png'}"
        return ListedShot(capture=Capture(**{**held, "file": file, "rig": frame.rig if frame.light else None}), pixels=(frame.columns, frame.rows), seconds=frame.shot.seconds or None)

    return tuple(listed(frame) for frame in requested(Side.CANDIDATE, medium.views, thickness=thickness) if frame.index == 0)


def told(text: str, /) -> Outcome[Capture]:
    """Reads what a person says of some pictures behind their name, by commas, as the capture that states it.

    A length is what they span, `0.8`, `80cm` or `12in`, and `600dpi` the resolution of a scan. `812,1040,3120,1052=30cm`
    holds a length between two pixels. A word names what they are (`photograph`, `scan`, `render`), their light
    (`raking`, a photographed sky), their view (`hand`) or their map (`height`), and `pieces` tells that each shows a piece of its own.

    Returns:
        One capture that stands for all of them, or the fault of a word that says nothing.
    """
    pixel, size = r"(\d*\.?\d+)", r"((?=[\d.]*[1-9])\d*\.?\d+)"
    length = re.compile(rf"(?:{pixel},{pixel},{pixel},{pixel}=)?{size}(dpi|{'|'.join(filter(None, UNITS))}|)")

    def read(part: str, /) -> Outcome[Capture]:
        word = re.sub(r"\s+", "", part).casefold()
        match found.groups() if (found := length.fullmatch(word)) else word:
            case (None, *_, dots, "dpi"):
                return Ok(Capture(width=Ruler(ends=((0.0, 0.0), (float(dots), 0.0)), meters=UNITS["in"]), provenance=Provenance(route=Route.SCAN)))
            case (None, *_, across, unit):
                return Ok(Capture(width=float(across) * UNITS[unit]))
            case (left, top, right, bottom, between, unit) if unit in UNITS:
                ruler = catch(Ruler, exception=ValueError)(ends=((float(left), float(top)), (float(right), float(bottom))), meters=float(between) * UNITS[unit])
                return ruler.map(lambda held: Capture(width=held)).map_error(partial(Fault.of, Reason.INVALID, f"#{part}"))
            case str() if word in WORDS:
                return Ok(WORDS[word])
            case _ if (light := spoken(part)) is not None and not get_close_matches(word, WORDS, cutoff=0.8):
                return Ok(msgspec.convert(light, Capture))
            case _:
                return Error(Fault.of(Reason.OUTSIDE, f"#{text}", part, member=f"80cm across, 600dpi of a scan, 812,1040,3120,1052=30cm between two pixels, or {', '.join(WORDS)}"))

    return completed(map(read, filter(None, map(str.strip, re.split(r",(?![\d.,\s]*=)", text))))).map(lambda held: reduce(Capture.over, reversed(held), Capture()))


# --- [SUBJECTS]


def pictured(lookup: Lookup, place: Place, /) -> tuple[Outcome[Subject], ...]:
    """Recognizes a picture or a clip, or a folder that holds some, as pictures of one thing."""
    return (captured(lookup, place, (Capture() if place.path.is_dir() else Capture(file=place.path.name),)),) if pictures(place.files) else ()


def captured(lookup: Lookup, place: Place, rows: tuple[Capture, ...], /) -> Outcome[Subject]:
    """Reads the pictures some rows name beside a place, each row over what a person says of them all, the width the lookup states, what a file is called and what its header says.

    Returns:
        The subject, without the pictures of a pattern that nothing reads as long as another one is left, or the faults of those a row names.
    """

    def gathered(said: Capture, /) -> Outcome[Subject]:
        usual = said.over(Capture(width=lookup.width, provenance=Provenance(specimen=place.name, input=place.name)))
        apart = frozenset((place.folder / row.file).resolve() for row in rows)
        found = tuple((read(capture, place.folder, lookup.cache), (place.folder / row.file).exists()) for row in rows for capture in spread(lookup, place.folder, row.over(usual), apart))
        omitted = tuple(fault.message for outcome, named in found if isinstance(outcome, Error) and not named for fault in outcome.error)
        kept = tuple(outcome for outcome, named in found if named or isinstance(outcome, Ok))
        return accumulated(kept or (outcome for outcome, _ in found)).map(partial(subject, omitted))

    def subject(omitted: tuple[str, ...], readings: tuple[Reading, ...], /) -> Subject:
        taken, aside = metered(readings, lambda reading: reading.bias, lambda reading: (reading.capture.names, reading.capture.place, reading.capture.specimen, reading.capture.width))
        captures = tuple(reading.capture for reading in taken)
        shown = tuple((capture.names, capture.index, capture.time) for capture in captures)
        origin = Provenance.agreed(*(capture.provenance for capture in captures))
        exposures = {"exposures": f"metered, with {', '.join(Path(reading.capture.file).name for reading in aside)} set aside"} if aside else {}
        frames = tuple(
            (copy.replace(frame, specimen=frame.specimen or origin.specimen, place=shown[:at].count(shown[at]) if captures[at].place is None else frame.place), Path(captures[at].file))
            for at, reading in enumerate(taken)
            for frame in reading.frames
        )
        identity = content_hash(Capture, sorted({frame.source for frame, _ in frames})).hex()
        source = Evidence(frames=frames, identity=identity, provenance=copy.replace(origin, settings={**origin.settings, **exposures}), omitted=omitted)
        return place.subject(source, medium=lookup.medium, thickness=next(filter(None, (capture.thickness for capture in captures)), None))

    return told(place.said).bind(gathered)


def pictures(files: Iterable[Path], /) -> tuple[Path, ...]:
    """Pictures and clips in the order a person counts them, each once where a camera wrote it twice."""
    shown = (file for file in files if file.suffix.lower() in STILLS | SUFFIXES | Clip.suffixes and not file.name.startswith("."))
    return tuple(sorted(distinct(shown), key=lambda file: (counted(file.stem), file.name)))


def spread(lookup: Lookup, folder: Path, row: Capture, apart: frozenset[Path], /) -> tuple[Capture, ...]:
    """Finds the pictures of a row, a pattern standing for all that no other row names, and reads what their names tell and the row does not.

    Numbered pictures of a pattern are the moments of a clip where a rate plays them, or where their medium has clips
    alone and no number is missing. Any other name can tell a light, `raking-2.jpg`, or a view of the medium and what
    it is shown in, `hand-raking.jpg`.

    Returns:
        One capture for each picture, or the row by its path where it names none.
    """
    named = (folder / row.file).resolve()
    alone = named.exists() or Path(row.file).is_absolute()
    found = (named,) if alone else tuple(file for file in pictures(folder.glob(row.file)) if file not in apart) or (named,)
    views, rate = () if lookup.medium is None else lookup.medium.views, row.rate or lookup.rate
    numbers = numbered(file.stem if file.suffix.lower() not in Clip.suffixes else "" for file in found)
    if len(numbers) > 1 and (rate is not None or (views and all(view.shot.rate for view in views) and numbers[-1] - numbers[0] == len(numbers) - 1)):
        return tuple(copy.replace(row, file=str(file), index=number - numbers[0], rate=rate) for file, number in zip(found, numbers, strict=True))
    names = {"-".join(condition.names): condition for condition in (*STANDARD, *(condition for view in views for condition in taken_in(view)))}

    def called(file: Path, /) -> Capture:
        name = re.sub(r"-(place)?\d+$", "", re.sub(r"[\s_]+", "-", file.stem.casefold()))
        return copy.replace(row.over(names.get(name, Conditions())), file=str(file), specimen=file.stem if row.specimen == "*" else row.specimen)

    return tuple(map(called, found))


# --- [FILES]


@cache
def clip_of(path: Path, /) -> Outcome[Clip]:
    """Reads the size, times and camera of a clip once a run."""
    return Clip.read(path)


@cache
def hashes_of(path: Path, /) -> Outcome[tuple[ContentHash, ...]]:
    """Hashes the pictures of a clip once a run."""
    return clip_of(path).bind(Clip.hashes)


def read(capture: Capture, folder: Path, cache: Path, /) -> Outcome[Reading]:
    """Reads what a file shows without keeping a picture: its size, content and times, and what its header says of it under all a capture states.

    A picture spans what the capture says, else what a scanner's resolution makes it, and else what the lens and the
    focus of a camera let guess. Camera raw and HEIC are developed into the cache once, and the capture then names the
    file they became. Skies a light is named after are fetched there too.

    Returns:
        The reading, or the fault of a file that holds no picture, of its card or of its light.
    """

    def shown(file: Path, /) -> Outcome[Reading]:
        held = copy.replace(capture, file=str(file))

        def framed(header: Capture, size: tuple[int, int], bias: float | None = None, /) -> Outcome[Reading]:
            known = held.over(header)
            exposed = Ok(known.white) if known.card is None else known.card.white(folder / (known.card.file or file))

            def reading(lit: Capture, white: tuple[float, float, float] | None, digest: ContentHash, /) -> Reading:
                frame = Frame.of(Side.REFERENCE, copy.replace(lit, white=white), size)
                return Reading(capture=lit, frames=(copy.replace(frame, source=digest.hex(), content=digest.hex()),), bias=bias)

            return combined(known.lit(folder, cache), exposed, file_hash(file)).map(reading)

        if file.suffix.lower() in Clip.suffixes:
            return clip_of(file).bind(lambda clip: framed(filmed(clip), clip.size).bind(partial(played, clip)))
        return Photograph.read(file).bind(lambda photo: framed(photographed(photo, held), photo.size, photo.bias if photo.bracketed else None))

    return developed(Path(capture.file), cache / "photos").bind(shown)


def photographed(photo: Photograph, held: Capture, /) -> Capture:
    """What the header of a still says of it. A camera names an exposure, and a scanner itself and a resolution finer than a screen's, which programs write into any file, so that a width follows from it for a scan alone."""
    said = next((route for told, route in ((photo.exposure_time, Route.PHOTOGRAPH), (photo.scanned, Route.SCAN)) if told is not None and photo.camera.name), Route.PICTURE)
    raw = Path(Path(held.file).stem).suffix.lower()
    notes = {"resolution": photo.scanned and f"{UNITS['in'] * (photo.density or 0.0):.0f} dpi spans {photo.scanned:.3g} m", "developed from": raw if raw in SUFFIXES else ""}
    origin = Provenance(
        route=said,
        producer=photo.camera.name or photo.software,
        renderer=photo.software,
        output_transform=photo.profile or f"untagged, shown as {'linear Rec.709' if photo.linear else 'sRGB'}",
        settings={**photo.settings, **{name: text for name, text in notes.items() if text}},
    )
    scanned = photo.scanned if layered(held.provenance, origin).route is Route.SCAN else None
    guessed = Conditions(width=photo.width, standpoint=Standpoint.of(photo), estimated=frozenset({Factor.WIDTH, Factor.STANDPOINT}))
    return Capture(width=scanned, distance=photo.focus, provenance=origin).over(guessed)


def filmed(clip: Clip, /) -> Capture:
    """What the header of a clip says of it, no rate where it holds one picture, which is a still."""
    camera = clip.camera.name
    origin = Provenance(route=Route.PHOTOGRAPH if camera else Route.PICTURE, producer=camera, output_transform=clip.profile or "untagged, shown as sRGB")
    return Capture(rate=clip.rate if len(clip.times) > 1 else None, provenance=origin)


def played(clip: Clip, held: Reading, /) -> Outcome[Reading]:
    """Gives each picture of a clip its moment, its content and the meters it spans: between stated ends as its own pictures show it coming nearer, and else as its view does."""
    (frame,), last = held.frames, clip.times[-1] or 1.0
    pictures = tuple(frame.at(index, frame.time + time, frame.rate or 1.0, time / last) for index, time in enumerate(clip.times)) if len(clip.times) > 1 else (frame,)
    closes = None if Factor.WIDTH in frame.unknown else held.capture.closes
    widths = Ok(tuple(picture.width for picture in pictures)) if closes is None else clip.spans(frame.width, closes)

    def shown(hashes: tuple[ContentHash, ...], widths: tuple[float, ...], /) -> Reading:
        return copy.replace(held, frames=tuple(copy.replace(picture, content=digest.hex(), width=width) for picture, digest, width in zip(pictures, hashes, widths, strict=True)))

    return combined(hashes_of(clip.path), widths).map(shown)


# --- [CODES]


def visited[T](frames: Iterable[tuple[Frame, Path]], use: Callable[[int, Codes], Outcome[T]], /) -> Outcome[tuple[T, ...]]:
    """Hands over what each frame shows of its source at the size and in the light it shows it, with its number, one picture in memory at a time."""
    parts = (Part(path=source, picture=frame.index, region=frame.native, size=(frame.columns, frame.rows), gain=frame.gain) for frame, source in frames)
    return read_parts(parts, use, clip=clip_of)


def displayed(frame: Frame, source: Path, /) -> Outcome[Codes]:
    """Reads the part of its source a frame shows."""
    return visited(((frame, source),), lambda _, codes: Ok(codes)).map(lambda held: held[0])
