"""Pictures of one thing: what a person, a manifest, a file name and the file itself say of each, read once into the frames a study stands beside others, and the display codes a frame shows."""

from collections.abc import Callable, Iterable, Mapping
import copy
from functools import cache, partial
from itertools import batched, chain, groupby
import math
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
from rasm.mahak.subjects.sources import Anchor, Evidence, Lookup, Provenance, Route, Subject
from rasm.mahak.views.frames import Frame, requested, Side
from rasm.mahak.views.lights import Light
from rasm.mahak.views.shots import Channel, Conditions, Scale, taken_in, View
from rasm.rasters.analysis.registration import magnified
from rasm.rasters.color.colorimetry import srgb_eotf
from rasm.rasters.files.clips import Clip, Part, read_parts
from rasm.rasters.files.exif import Photograph
from rasm.rasters.files.formats import Format
from rasm.rasters.files.images import write_codes
from rasm.rasters.files.photos import develop, distinct, SUFFIXES
from rasm.records.faults import accumulated, combined, completed, Fault, Outcome, Reason
from rasm.records.fields import Finite, Name, Positive, Unit
from rasm.records.hashes import content_hash, ContentHash, file_hash
from rasm.records.iterables import grouped
from rasm.records.names import counted

# --- [VALUES] ---------------------------------------------------------------------------

MANIFEST: Final = "captures.json"
STILLS: Final = frozenset(suffix for row in Format.readable() for suffix in row.suffixes) - Clip.suffixes - SUFFIXES
UNITS: Final[Mapping[str, float]] = {"": 1.0, "m": 1.0, "cm": 0.01, "mm": 0.001, "in": 0.0254}

# --- [TYPES] ----------------------------------------------------------------------------

type Codes = NDArray[numpy.uint8]

# --- [MANIFESTS]


class Card(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """A patch of known reflectance in a picture, by its left, top, width and height in pixels, in a `file` of its own where it was taken apart in the same light."""

    bounds: tuple[int, int, Annotated[int, msgspec.Meta(ge=1)], Annotated[int, msgspec.Meta(ge=1)]]
    reflectance: Unit = 0.18
    file: str = ""


class Ruler(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """A known length in a picture: both its ends in pixels from the top left, and the meters between them. A coin lends the ends of its diameter, a scale bar those of its line."""

    ends: tuple[tuple[Finite, Finite], tuple[Finite, Finite]]
    meters: Positive

    def __post_init__(self) -> None:
        """Refuses a length without two ends."""
        if self.ends[0] == self.ends[1]:
            raise ValueError("both ends of a ruler lie on one pixel")

    def width(self, columns: int, /) -> float:
        """Meters that columns of its picture span."""
        return columns * self.meters / math.dist(*self.ends)


class Capture(Conditions, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """A still, a clip or one numbered frame, and the conditions it was taken in, a `specimen` of `*` naming a piece for each file.

    `place` counts the places of one thing. Pictures of one view in one light that state none are counted in their
    order. `ruler` is a known length in the picture, which decides its width, and `card` a patch of known reflectance.
    `closes` is the meters a clip that comes nearer spans at its end.
    """

    file: Name
    place: int | None = None
    ruler: Ruler | None = None
    card: Card | None = None
    closes: Positive | None = None

    def over(self, other: Conditions, /) -> "Capture":
        """Takes what it leaves out from another, apart from a ruler where it states its width."""
        held = {field.name: getattr(other, field.name) for field in msgspec.structs.fields(other) if getattr(self, field.name) == field.default}
        return msgspec.convert({**msgspec.structs.asdict(self), **held, **({} if self.width is None else {"ruler": self.ruler})}, Capture)


class Captures(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """The manifest of one thing: its origin, every view of it and what it stands beside.

    Whatever it leaves out comes from the pictures themselves. A capture can name them by a pattern, `*.jpg`, for all
    that no other capture names, and a manifest without captures takes every picture beside it.
    """

    name: str = ""
    medium: Medium | None = None
    provenance: Provenance = Provenance()
    captures: tuple[Capture, ...] = ()
    families: frozenset[str] = frozenset()
    reference: str = ""
    anchor: Anchor | None = None


class ListedShot(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """One picture a producer is to take: the entry its manifest takes, the columns and rows to take it at and the seconds a clip lasts."""

    capture: Capture
    pixels: tuple[int, int]
    seconds: float | None = None

    @override
    def __str__(self) -> str:
        columns, rows = self.pixels
        return f"{self.capture.file}: {', '.join((f'{columns} by {rows} px', *self.capture.amounts, *(f'{seconds:g} s long' for seconds in (self.seconds,) if seconds is not None)))}"


class Reading(msgspec.Struct, frozen=True, kw_only=True):
    """What one file holds and says of itself: its capture with the width that is settled, a frame for each picture, its origin and the stops a camera set it apart by in a row of exposures."""

    capture: Capture
    frames: tuple[Frame, ...]
    origin: Provenance
    bracket: float | None = None


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [MANIFESTS]


def shots(medium: Medium, /, *, thickness: PositiveFloat | None = None) -> tuple[ListedShot, ...]:
    """Print every picture a complete grade of a medium needs, each as the entry a capture manifest takes.

    Args:
        medium: What the pictures are graded as.
        thickness: Meters light from behind crosses in the substance, which adds its views in that light.

    Returns:
        One entry for each still and each clip, its file named for what it shows.
    """

    def listed(frame: Frame, /) -> ListedShot:
        still = copy.replace(frame, index=None, time=None)
        held = {name: getattr(still, name) for name in Capture.__struct_fields__ if name in Frame.__struct_fields__}
        capture = msgspec.convert({**held, "file": f"{still.match}.{'png' if frame.rate is None else 'mov'}", "rig": frame.lighting}, Capture)
        return ListedShot(capture=capture, pixels=(frame.columns, frame.rows), seconds=frame.shot.seconds or None)

    return tuple(listed(frame) for frame in requested(Side.CANDIDATE, medium.views, thickness=thickness) if frame.index in {None, 0})


def told(text: str, /) -> Outcome[Captures]:
    """Reads what a person says of some pictures behind their name, by commas, as the manifest that states it.

    A length is what they span, `0.8`, `80cm` or `12in`, and `600dpi` the resolution of a scan. `812,1040,3120,1052=30cm`
    holds a length between two pixels. A word names what they are (`photograph`, `scan`, `render`), their light
    (`raking`), their view (`hand`) or their map (`height`), and `pieces` tells that each shows a piece of its own.

    Returns:
        The manifest of one capture that stands for all of them, or the fault of a word that says nothing.
    """
    pixel, size = r"\d*\.?\d+", r"(?=[\d.]*[1-9])\d*\.?\d+"
    kinds = ("route", (Route.PHOTOGRAPH, Route.SCAN, Route.RENDER)), ("light", Light), ("view", View), ("channel", Channel)
    names: Mapping[str, Mapping[str, str]] = {**{str(name): {field: str(name)} for field, kind in kinds for name in kind}, "pieces": {"specimen": "*"}}

    def read(part: str, /) -> Outcome[Mapping[str, object]]:
        found = re.fullmatch(rf"(?:(?P<ends>{pixel}(?:,{pixel}){{3}})=)?(?P<length>{size})(?P<unit>dpi|{'|'.join(filter(None, UNITS))}|)", part)
        match (None, "", "") if found is None else (found["ends"], found["length"], found["unit"]):
            case None, "", _ if part in names:
                return Ok(names[part])
            case None, str(length), "dpi" if length:
                return Ok({"route": Route.SCAN, "ruler": Ruler(ends=((0.0, 0.0), (float(length), 0.0)), meters=UNITS["in"])})
            case None, str(length), unit if length:
                return Ok({"width": float(length) * UNITS[unit]})
            case str(ends), length, unit if unit in UNITS:
                left, top, right, bottom = map(float, ends.split(","))
                ruler = catch(Ruler, exception=ValueError)(ends=((left, top), (right, bottom)), meters=float(length) * UNITS[unit])
                return ruler.map(lambda held: {"ruler": held}).map_error(partial(Fault.of, Reason.INVALID, f"#{part}"))
            case _:
                return Error(Fault.of(Reason.OUTSIDE, f"#{text}", part, member=f"80cm across, 600dpi of a scan, 812,1040,3120,1052=30cm between two pixels, or {', '.join(names)}"))

    def stated(rows: tuple[Mapping[str, object], ...], /) -> Captures:
        held = {"file": "*", **{name: value for row in rows for name, value in row.items()}}
        return Captures(provenance=Provenance(route=msgspec.convert(held.pop("route", Route.PICTURE), Route)), captures=(msgspec.convert(held, Capture),))

    return completed(map(read, filter(None, re.split(r",(?![\d.,]*=)", re.sub(r"\s+", "", text).casefold())))).map(stated)


# --- [SUBJECTS]


def captured(lookup: Lookup, path: Path, word: str, held: Captures, known: Captures, /) -> Outcome[Subject]:
    """Reads the pictures of a file, a folder or a manifest, completed by what a person knows of them and what their names and headers say.

    Returns:
        The subject, without the pictures of a pattern that nothing reads as long as another one is left, or the faults of those a manifest names.
    """
    folder, own, medium = path if path.is_dir() else path.parent, f"{path.parent.name}/{path.name}", held.medium or lookup.medium
    name, provenance = held.name or own, held.provenance.filled(known.provenance)
    given = held.captures or (Capture(file=path.name if path.is_file() and pictures((path,)) else "*"),)
    rows = tuple(row.over(known.captures[0]).over(Conditions(width=lookup.width)) for row in given)
    apart = frozenset((folder / row.file).resolve() for row in rows)
    near = copy.replace(lookup, medium=medium, folder=folder)
    found = tuple((read(capture, lookup.cache, provenance.route), (folder / row.file).exists()) for row in rows for capture in spread(near, row, apart))
    faults = tuple(chain.from_iterable(outcome.error for outcome, stated in found if isinstance(outcome, Error) and not stated))
    kept = tuple(outcome for outcome, stated in found if stated or isinstance(outcome, Ok))

    def subject(readings: tuple[Reading, ...], /) -> Subject:
        taken, aside = metered(readings)
        origin = provenance.filled(*(reading.origin for reading in taken))
        settings = {**origin.settings, **({"exposures": f"metered, with {', '.join(Path(reading.capture.file).name for reading in aside)} set aside"} if aside else {})}
        source = copy.replace(origin, specimen=origin.specimen or name, input=origin.input or own, settings=settings)
        alike = grouped(((reading.capture.names, reading.capture.index, reading.capture.time), at) for at, reading in enumerate(taken) if reading.capture.place is None)
        places = {at: place for group in alike.values() for place, at in enumerate(group)}
        frames = tuple(
            (copy.replace(frame, specimen=frame.specimen or source.specimen, place=places.get(at, reading.capture.place or 0)), Path(reading.capture.file))
            for at, reading in enumerate(taken)
            for frame in reading.frames
        )
        return Subject(
            name=name,
            word=word,
            source=Evidence(frames=frames, identity=content_hash(Captures, sorted({frame.source for frame, _ in frames})).hex(), provenance=source, omitted=tuple(fault.message for fault in faults)),
            medium=medium,
            reference=held.reference,
            folder=folder,
            thickness=next((frame.thickness for frame, _ in frames if frame.thickness is not None), None),
            families=held.families,
            anchor=held.anchor,
        )

    return accumulated(kept or (outcome for outcome, _ in found)).map(subject)


def pictured(lookup: Lookup, path: Path, files: tuple[Path, ...], word: str, said: str, /) -> Outcome[Subject] | None:
    """Recognizes a picture or a clip, or a folder that holds some, as pictures of one thing."""
    return told(said).bind(partial(captured, lookup, path, word, Captures())) if pictures(files) else None


def pictures(files: Iterable[Path], /) -> tuple[Path, ...]:
    """Pictures and clips in the order a person counts them, each once where a camera wrote it twice."""
    shown = (file for file in files if file.suffix.lower() in STILLS | SUFFIXES | Clip.suffixes and not file.name.startswith("."))
    return tuple(sorted(distinct(shown), key=lambda file: (counted(file.stem), file.name)))


def spread(lookup: Lookup, row: Capture, apart: frozenset[Path], /) -> tuple[Capture, ...]:
    """Finds the pictures of a row, a pattern standing for all that no other row names, and reads what their names tell and the row does not.

    Numbered pictures of a pattern are the moments of a clip where a rate plays them, or where their medium has clips
    alone and no number is missing. Any other name can tell a light, `raking-2.jpg`, or a view of the medium and what
    it is shown in, `hand-raking.jpg`.

    Returns:
        One capture for each picture, or the row by its path where it names none.
    """
    stated = row if row.card is None or not row.card.file else copy.replace(row, card=copy.replace(row.card, file=str((lookup.folder / row.card.file).resolve())))
    found = () if (lookup.folder / row.file).exists() else tuple(file for file in pictures(lookup.folder.glob(row.file)) if file not in apart)
    numbers = tuple(int(digits[-1]) for file in found if file.suffix.lower() not in Clip.suffixes and (digits := re.findall(r"\d+", file.stem)))
    rate, views = row.rate or lookup.rate, () if lookup.medium is None else lookup.medium.views
    played = rate is not None or (bool(views and numbers) and all(view.shot.rate is not None for view in views) and numbers[-1] - numbers[0] == len(found) - 1)
    names: Mapping[str, Conditions] = {**{str(light): Conditions(light=light) for light in Light}, **{"-".join(condition.names): condition for view in views for condition in taken_in(view)}}

    def named(file: Path, /) -> Capture:
        said = names.get(re.sub(r"-(place)?\d+$", "", re.sub(r"[\s_]+", "-", file.stem.casefold())), Conditions())
        return copy.replace(stated.over(said), file=str(file), specimen=file.stem if stated.specimen == "*" else stated.specimen)

    match found:
        case (_, _, *_) if played and len(numbers) == len(found) and len({re.sub(r"\d+(?!.*\d)", "", file.stem) for file in found}) == 1:
            return tuple(copy.replace(stated, file=str(file), index=number - numbers[0], rate=rate) for file, number in zip(found, numbers, strict=True))
        case _:
            return tuple(map(named, found or ((lookup.folder / row.file).resolve(),)))


def metered(readings: tuple[Reading, ...], /) -> tuple[tuple[Reading, ...], tuple[Reading, ...]]:
    """Parts the metered picture of each row of exposures a camera took of one thing, and every other picture, from the exposures beside it."""
    rows = groupby(readings, key=lambda reading: (reading.bracket is not None, copy.replace(reading.capture, file="")))
    alike = tuple((bracketed, tuple(group)) for (bracketed, _), group in rows)
    taken = tuple(row for bracketed, group in alike for row in batched(group, len({reading.bracket for reading in group}) if bracketed else 1, strict=False))
    middle = tuple(sorted(row, key=lambda reading: reading.bracket or 0.0)[len(row) // 2] for row in taken)
    return middle, tuple(reading for row, first in zip(taken, middle, strict=True) for reading in row if reading is not first)


# --- [FILES]


@cache
def clip_of(path: Path, /) -> Outcome[Clip]:
    """Reads the size, times and camera of a clip once a run."""
    return Clip.read(path)


@cache
def hashes_of(path: Path, /) -> Outcome[tuple[ContentHash, ...]]:
    """Hashes the pictures of a clip once a run."""
    return clip_of(path).bind(Clip.hashes)


def read(capture: Capture, cache: Path, route: Route = Route.PICTURE, /) -> Outcome[Reading]:
    """Reads what the file of a capture holds without keeping a picture: its size, content and times, the instrument with its lens and exposure, the width it spans and the exposure a card settles.

    A width comes from the first of these that has one: a ruler of the capture, the capture itself, the resolution of a
    scanner, and the lens and focus distance of a camera, which only estimate it. A `route` tells what the picture is.
    Without one, a camera names an exposure, and a scanner itself and a resolution finer than a screen's, which programs
    write into any file. Camera raw and HEIC are developed into `cache` once, and the capture names the file they became.

    Returns:
        The reading, a capture that names a view and leaves out its form or elevation taking those of the view, or the fault of a file that holds no picture.
    """
    file, card = Path(capture.file), capture.card

    def settled(size: tuple[int, int], scanned: float | None = None, estimated: float | None = None, /, *, focus: float | None = None) -> tuple[Capture, Frame]:
        ruled = None if capture.ruler is None else capture.ruler.width(size[0])
        known = ((ruled, Scale.STATED), (capture.width, capture.scale), (scanned, Scale.STATED), (estimated, Scale.ESTIMATED))
        span, scale = next(((meters, scale) for meters, scale in known if meters is not None), (None, Scale.STATED))
        held = copy.replace(capture, width=span, scale=scale, distance=capture.distance or focus)
        time = held.index / held.rate if held.time is None and held.index is not None and held.rate is not None else held.time
        return held, copy.replace(Frame.of(Side.REFERENCE, held), time=time, columns=size[0], rows=size[1])

    def moving(clip: Clip, /) -> Outcome[Reading]:
        camera, (primaries, transfer, matrix, _), (held, one) = clip.camera.name, clip.cicp, settled(clip.size)
        tags = "untagged, shown as sRGB" if {primaries, transfer} == {2} else f"color tags {primaries}-{transfer}-{matrix}"
        origin = Provenance(route=Route.PHOTOGRAPH if camera else Route.PICTURE, producer=camera, output_transform=tags)

        def shown(hashes: tuple[ContentHash, ...], shares: tuple[float, ...], /) -> Reading:
            moments = enumerate(zip(clip.times, hashes, shares, strict=True))
            frames = tuple(
                copy.replace(one, content=digest.hex(), index=index, time=(held.time or 0.0) + time, rate=clip.rate or held.rate, width=None if held.width is None else held.width * share)
                for index, (time, digest, share) in moments
            )
            return Reading(capture=held, frames=frames if len(frames) > 1 else (copy.replace(one, content=hashes[0].hex()),), origin=origin)

        return combined(hashes_of(file), closing(clip, held)).map(shown)

    def still(photo: Photograph, /) -> Outcome[Reading]:
        camera, scanned = photo.camera.name, photo.scanned
        said = Route.PICTURE if not camera else Route.PHOTOGRAPH if photo.exposure_time is not None else Route.PICTURE if scanned is None else Route.SCAN
        origin = said if route is Route.PICTURE else route
        held, frame = settled(photo.size, scanned if origin is Route.SCAN else None, photo.width if said is Route.PHOTOGRAPH else None, focus=photo.focus)
        settings = {**photo.settings, **({} if scanned is None else {"resolution": f"{UNITS['in'] * (photo.density or 0.0):.0f} dpi spans {scanned:.3g} m"})}
        tags = photo.profile or f"untagged, shown as {'linear Rec.709' if photo.linear else 'sRGB'}"
        return Ok(
            Reading(
                capture=held,
                frames=(frame,),
                origin=Provenance(route=origin, producer=camera or photo.software, renderer=photo.software, output_transform=tags, settings=settings),
                bracket=photo.bias if photo.bracketed else None,
            )
        )

    def developed(digest: bytes, /) -> Outcome[Reading]:
        target = cache / "photos" / digest.hex() / f"{file.name}.tif"
        ready = Ok(target) if target.is_file() else develop(file, target)
        return ready.bind(lambda held: read(copy.replace(capture, file=str(held)), cache, route)).map(
            lambda reading: copy.replace(reading, origin=copy.replace(reading.origin, settings={**reading.origin.settings, "developed from": file.suffix.lower()}))
        )

    def filed(reading: Reading, white: tuple[float, float, float] | None, digest: bytes, /) -> Reading:
        return copy.replace(reading, frames=tuple(copy.replace(frame, white=white, source=digest.hex(), content=frame.content or digest.hex()) for frame in reading.frames))

    if file.suffix.lower() in SUFFIXES:
        return file_hash(file).bind(developed)
    held = clip_of(file).bind(moving) if file.suffix.lower() in Clip.suffixes else Photograph.read(file).bind(still)
    return combined(held, Ok(capture.white) if card is None else white(Path(card.file) if card.file else file, card), file_hash(file)).map(filed)


def closing(clip: Clip, capture: Capture, /) -> Outcome[tuple[float, ...]]:
    """Shares of its first width each picture of a clip spans, between stated ends as its own pictures show it coming nearer, and else as its view does."""
    match capture:
        case Capture(width=float(width), closes=float(closes)):
            numbers = tuple(dict.fromkeys(round(float(at)) for at in numpy.linspace(0, len(clip.times) - 1, min(48, len(clip.times)))))
            planes = clip.frames(numbers, lambda _, codes: Ok(codes[:: max(1, min(codes.shape[:2]) // 512), :: max(1, min(codes.shape[:2]) // 512)].mean(-1)))
        case _:
            return Ok(tuple(capture.shot.closing(time / (clip.times[-1] or 1.0)) for time in clip.times))

    def shares(nearer: tuple[float, ...], /) -> tuple[float, ...]:
        steps, whole = numpy.log(nearer), math.log(width / closes)
        seen = steps / steps[-1] if whole and math.isclose(steps[-1], whole, rel_tol=0.35) else numpy.linspace(0.0, 1.0, len(numbers))
        return tuple(numpy.exp(-whole * numpy.interp(numpy.arange(len(clip.times)), numbers, seen)).tolist())

    return planes.map(magnified).map(shares)


def white(path: Path, card: Card, /) -> Outcome[tuple[float, float, float] | None]:
    """Reads the linear Rec.709 a white surface shows in the light of a card, or nothing where the card is clipped or black."""

    def lit(codes: Codes, /) -> tuple[float, float, float] | None:
        levels = codes.reshape(-1, 3).mean(0)
        red, green, blue = (float(light) / max(card.reflectance, 1e-3) for light in srgb_eotf(codes / 255.0).reshape(-1, 3).mean(0))
        return (red, green, blue) if levels.min() > 2.0 and levels.max() < 253.0 else None

    left, top, width, height = card.bounds
    return displayed(Frame(side=Side.REFERENCE, index=0, columns=width, rows=height, bounds=(left, top, width, height)), path).map(lit)


# --- [CODES]


def visited[T](frames: Iterable[tuple[Frame, Path]], use: Callable[[int, Codes], Outcome[T]], /) -> Outcome[tuple[T, ...]]:
    """Hands over what each frame shows of its source at the size and in the light it shows it, with its number, one picture in memory at a time."""
    parts = (Part(path=source, picture=frame.index or 0, region=frame.native, size=(frame.columns, frame.rows), gain=frame.gain) for frame, source in frames)
    return read_parts(parts, use, clip=clip_of)


def displayed(frame: Frame, source: Path, /) -> Outcome[Codes]:
    """Reads the part of its source a frame shows."""
    return visited(((frame, source),), lambda _, codes: Ok(codes)).map(lambda held: held[0])


def write_shown(rows: Iterable[tuple[Frame, Path, Path]], /) -> Outcome[None]:
    """Writes the part each frame shows of a source to a file."""
    asked = tuple(rows)
    return visited(((frame, source) for frame, source, _ in asked), lambda at, codes: write_codes(asked[at][2], codes)).map(lambda _: None)
