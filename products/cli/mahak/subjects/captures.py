"""Pictures of one thing: what a manifest, a person, a file name and a header say of each, laid over each other and read once into frames."""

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
from rasm.records.hashes import content_hash, file_hash
from rasm.records.names import counted, numbered
from rasm.records.structs import layered

# --- [TYPES] ----------------------------------------------------------------------------

type Codes = NDArray[numpy.uint8]


class Card(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """A patch of known reflectance by its left, top, width and height in pixels, in a `file` of its own where it was taken apart in the same light."""

    bounds: tuple[int, int, Annotated[int, msgspec.Meta(ge=1)], Annotated[int, msgspec.Meta(ge=1)]]
    reflectance: Unit = 0.18
    file: str = ""

    def white(self, path: Path, /) -> Outcome[tuple[float, float, float] | None]:
        """Reads the linear Rec.709 a white surface shows in its light, nothing where it is clipped or black."""
        part = Part(path=path, region=self.bounds, size=self.bounds[2:])
        return read_parts((part,), lambda _, codes: Ok(card_white(codes, self.reflectance)), clip=clip_of).map(lambda held: held[0])


class Capture(Conditions, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """All that is said of a picture, a clip or one numbered frame, by whoever says it, or of every file a pattern names.

    A `specimen` of `*` is a piece for each file, and pictures of one view without a `place` count up in their order.
    `closes` is the meters a clip that comes nearer spans at its end, `bias` the stops a camera set it apart by in a row of exposures.
    """

    file: Name = "*"
    place: int | None = None
    card: Card | None = None
    closes: Positive | None = None
    bias: float | None = None
    provenance: Provenance = Provenance()


class ListedShot(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """One picture to take: the entry its manifest takes, its columns and rows, and the seconds a clip lasts."""

    capture: Capture
    pixels: tuple[int, int]
    seconds: float | None = None

    @override
    def __str__(self) -> str:
        (columns, rows), amounts = self.pixels, Frame.of(Side.CANDIDATE, self.capture, self.pixels).amounts
        return f"{self.capture.file}: {', '.join(filter(None, (f'{columns} by {rows} px', *amounts, self.seconds and f'{self.seconds:g} s long')))}"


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

clip_of = cache(Clip.read)
hashes_of = cache(Clip.hashes)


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
    """Reads what a person says of some pictures behind their name, by commas: a length they span (`80cm`), the resolution of a scan (`600dpi`), a length between two pixels (`812,1040,3120,1052=30cm`), and words."""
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


def pictures(files: Iterable[Path], /) -> tuple[Path, ...]:
    """Pictures and clips in the order a person counts them, each once where a camera wrote it twice."""
    shown = (file for file in files if file.suffix.lower() in STILLS | SUFFIXES | Clip.suffixes and not file.name.startswith("."))
    return tuple(sorted(distinct(shown), key=lambda file: (counted(file.stem), file.name)))


def pictured(lookup: Lookup, place: Place, /) -> tuple[Outcome[Subject], ...]:
    """Recognizes a picture or a clip, or a folder that holds some, as pictures of one thing."""
    return (captured(lookup, place, (Capture() if place.path.is_dir() else Capture(file=place.path.name),)),) if pictures(place.files) else ()


def captured(lookup: Lookup, place: Place, rows: tuple[Capture, ...], /) -> Outcome[Subject]:
    """Reads the pictures some rows name beside a place, each row over what a person says of them all. One that a pattern finds and nothing reads is left out as long as another is left."""
    folder, name = place.path if place.path.is_dir() else place.path.parent, f"{place.path.parent.name}/{place.path.name}"

    def gathered(said: Capture, /) -> Outcome[Subject]:
        usual = said.over(Capture(width=lookup.width, provenance=Provenance(specimen=name, input=name)))
        apart = frozenset((folder / row.file).resolve() for row in rows)
        found = tuple((read(capture, folder, lookup.cache), (folder / row.file).exists()) for row in rows for capture in spread(lookup, folder, row.over(usual), apart))
        omitted = tuple(fault.message for outcome, named in found if isinstance(outcome, Error) and not named for fault in outcome.error)
        kept = tuple(outcome for outcome, named in found if named or isinstance(outcome, Ok))
        return accumulated(kept or (outcome for outcome, _ in found)).map(partial(subject, omitted))

    def subject(omitted: tuple[str, ...], read: tuple[tuple[Capture, tuple[Frame, ...]], ...], /) -> Subject:
        taken, aside = metered(read, lambda row: row[0].bias, lambda row: (row[0].names, row[0].place, row[0].specimen, row[0].width))
        shown = tuple((capture.names, capture.index, capture.time) for capture, _ in taken)
        origin = Provenance.agreed(*(capture.provenance for capture, _ in taken))
        exposures = {"exposures": f"metered, with {', '.join(Path(capture.file).name for capture, _ in aside)} set aside"} if aside else {}
        frames = tuple(
            (copy.replace(frame, specimen=frame.specimen or origin.specimen, place=shown[:at].count(shown[at]) if capture.place is None else frame.place), Path(capture.file))
            for at, (capture, held) in enumerate(taken)
            for frame in held
        )
        identity = content_hash(Capture, sorted({frame.source for frame, _ in frames})).hex()
        source = Evidence(frames=frames, identity=identity, provenance=copy.replace(origin, settings={**origin.settings, **exposures}), omitted=omitted)
        thickness = next((capture.thickness for capture, _ in taken if capture.thickness), None)
        return Subject(name=name, word=place.word, source=source, medium=lookup.medium, folder=folder, thickness=thickness)

    return told(place.said).bind(gathered)


def spread(lookup: Lookup, folder: Path, row: Capture, apart: frozenset[Path], /) -> tuple[Capture, ...]:
    """Finds the pictures of a row, a pattern standing for all no other row names, with what their names tell: the moments of a clip by their numbers, or a view and a light, `hand-raking-2.jpg`."""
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


def read(capture: Capture, folder: Path, cache: Path, /) -> Outcome[tuple[Capture, tuple[Frame, ...]]]:
    """Reads the frames a file shows, keeping no picture, and what its header adds to all that is said of it. Raw and HEIC photographs are developed into the cache, and skies fetched there."""

    def framed(known: Capture, size: tuple[int, int], /) -> Outcome[tuple[Capture, Frame]]:
        file = Path(known.file)
        exposed = Ok(known.white) if known.card is None else known.card.white(folder / (known.card.file or file))
        return combined(known.lit(folder, cache), exposed, file_hash(file)).map(
            lambda lit, white, digest: (lit, copy.replace(Frame.of(Side.REFERENCE, copy.replace(lit, white=white), size), source=digest.hex(), content=digest.hex()))
        )

    def played(clip: Clip, held: Capture, frame: Frame, /) -> Outcome[tuple[Capture, tuple[Frame, ...]]]:
        last = clip.times[-1] or 1.0
        pictures = tuple(frame.at(index, frame.time + time, frame.rate or 1.0, time / last) for index, time in enumerate(clip.times)) if len(clip.times) > 1 else (frame,)
        closes = None if Factor.WIDTH in frame.unknown else held.closes
        widths = Ok(tuple(picture.width for picture in pictures)) if closes is None else clip.spans(frame.width, closes)
        return combined(hashes_of(clip), widths).map(
            lambda hashes, widths: (held, tuple(copy.replace(picture, content=digest.hex(), width=width) for picture, digest, width in zip(pictures, hashes, widths, strict=True)))
        )

    def shown(file: Path, /) -> Outcome[tuple[Capture, tuple[Frame, ...]]]:
        held = copy.replace(capture, file=str(file))
        if file.suffix.lower() in Clip.suffixes:
            return clip_of(file).bind(lambda clip: framed(headed(held, clip), clip.size).bind(lambda row: played(clip, *row)))
        return Photograph.read(file).bind(lambda photo: framed(headed(held, photo), photo.size)).map(lambda row: (row[0], (row[1],)))

    return developed(Path(capture.file), cache / "photos").bind(shown)


def headed(held: Capture, file: Photograph | Clip, /) -> Capture:
    """Completes what is said of a file by its header. A lens and its focus only guess a width, and a resolution tells one of a scan alone, as programs write it into any file."""
    camera = file.camera.name
    if isinstance(file, Clip):
        origin = Provenance(route=Route.PHOTOGRAPH if camera else Route.PICTURE, producer=camera, output_transform=file.profile or "untagged, shown as sRGB")
        return held.over(Capture(rate=file.rate if len(file.times) > 1 else None, provenance=origin))
    said = next((route for told, route in ((file.exposure_time, Route.PHOTOGRAPH), (file.scanned, Route.SCAN)) if told is not None and camera), Route.PICTURE)
    raw = Path(Path(held.file).stem).suffix.lower()
    notes = {"resolution": file.scanned and f"{UNITS['in'] * (file.density or 0.0):.0f} dpi spans {file.scanned:.3g} m", "developed from": raw if raw in SUFFIXES else ""}
    origin = Provenance(
        route=said,
        producer=camera or file.software,
        renderer=file.software,
        output_transform=file.profile or f"untagged, shown as {'linear Rec.709' if file.linear else 'sRGB'}",
        settings={**file.settings, **{name: text for name, text in notes.items() if text}},
    )
    scanned = file.scanned if layered(held.provenance, origin).route is Route.SCAN else None
    header = Capture(width=scanned, distance=file.focus, bias=file.bias if file.bracketed else None, provenance=origin)
    return held.over(header).over(Conditions(width=file.width, standpoint=Standpoint.of(file), estimated=frozenset({Factor.WIDTH, Factor.STANDPOINT})))


def visited[T](frames: Iterable[tuple[Frame, Path]], use: Callable[[int, Codes], Outcome[T]], /) -> Outcome[tuple[T, ...]]:
    """Hands over what each frame shows of its source, at its size and in its light, with its number, holding one picture at a time."""
    parts = (Part(path=source, picture=frame.index, region=frame.native, size=(frame.columns, frame.rows), gain=frame.gain) for frame, source in frames)
    return read_parts(parts, use, clip=clip_of)


def displayed(frame: Frame, source: Path, /) -> Outcome[Codes]:
    """Reads the part of its source a frame shows."""
    return visited(((frame, source),), lambda _, codes: Ok(codes)).map(lambda held: held[0])
