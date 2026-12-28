"""Pictures of one thing: what a manifest, a person, a file name and a header say of each, laid over each other and read once into frames."""

from collections.abc import Callable, Iterable, Mapping
import copy
from difflib import get_close_matches
from functools import cache, partial
from glob import has_magic
from itertools import chain
from pathlib import Path
import re
from typing import Annotated, Final, override

from cyclopts.types import PositiveFloat
from expression import Error, Ok
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.lighting_design.rigs.skies import PhotographedSky
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.sources import Evidence, Lookup, Place, Provenance, Route, Subject
from rasm.mahak.views.frames import Conditions, Factor, Frame, requested, Ruler, Side, STANDARD, taken_in
from rasm.mahak.views.lights import Light, SKY, Standpoint, SunAngles
from rasm.mahak.views.shots import Channel, View
from rasm.rasters.analysis.metering import card_white, gray_tint
from rasm.rasters.files.clips import Clip, Part, read_parts
from rasm.rasters.files.exif import Photograph
from rasm.rasters.files.formats import Format
from rasm.rasters.files.photos import developed, distinct, metered, SUFFIXES
from rasm.records.faults import accumulated, combined, completed, converted_value, Fault, Outcome, Reason
from rasm.records.fields import Name, Positive, Unit
from rasm.records.files import nearest_folder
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

    A `*` in its `specimen` stands for the name of each file, so that each shows a piece of its own. Pictures of one view
    without a `place` count up in their order. `closes` is the meters a clip that comes nearer spans at its end, `bias` the
    stops a camera set it apart by in a row of exposures.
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
        lasts = f"{self.seconds:g} s long" if self.seconds else ""
        return f"{self.capture.file}: {', '.join(filter(None, (Frame.of(Side.CANDIDATE, self.capture, self.pixels).description, lasts)))}"


# --- [VALUES] ---------------------------------------------------------------------------

MANIFEST: Final = "captures.json"
STILLS: Final = frozenset(suffix for row in Format.readable() for suffix in row.suffixes) - Clip.suffixes - SUFFIXES
UNITS: Final[Mapping[str, float]] = {"": 1.0, "m": 1.0, "cm": 0.01, "mm": 0.001, "in": 0.0254}
WORDS: Final[Mapping[str, Capture]] = {
    **{str(route): Capture(provenance=Provenance(route=route)) for route in (Route.PHOTOGRAPH, Route.SCAN, Route.RENDER, Route.APPROXIMATED, Route.PROCEDURAL)},
    **{str(light): Capture(light=light) for light in Light},
    **{str(view): Capture(view=view) for view in View},
    **{str(channel): Capture(channel=channel) for channel in Channel},
    "upright": Capture(slope=90.0),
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
    """Reads what a person says of some pictures behind their name, by commas, the later word before an earlier one: a length they span (`80cm`), the resolution of a scan (`600dpi`), a length between two pixels (`812,1040,3120,1052=30cm`), a sun (`sun:35:60:0.1`), a photographed sky, and words."""
    pixel, size = r"(\d*\.?\d+)", r"((?=[\d.]*[1-9])\d*\.?\d+)"
    length = re.compile(rf"(?:{pixel},{pixel},{pixel},{pixel}=)?{size}(dpi|{'|'.join(filter(None, UNITS))}|)")

    def read(part: str, /) -> Outcome[Capture]:
        word, said = re.sub(r"\s+", "", part).casefold(), f"#{part.strip()}"
        match found.groups() if (found := length.fullmatch(word)) else word:
            case (None, *_, dots, "dpi"):
                return Ok(Capture(width=Ruler(ends=((0.0, 0.0), (float(dots), 0.0)), meters=UNITS["in"]), provenance=Provenance(route=Route.SCAN)))
            case (None, *_, across, unit):
                return Ok(Capture(width=float(across) * UNITS[unit]))
            case (left, top, right, bottom, between, unit) if unit in UNITS:
                ruler = catch(Ruler, exception=ValueError)(ends=((float(left), float(top)), (float(right), float(bottom))), meters=float(between) * UNITS[unit])
                return ruler.map(lambda held: Capture(width=held)).map_error(partial(Fault.of, Reason.INVALID, said))
            case str() if re.fullmatch(r"sun(:-?\d*\.?\d+){1,3}", word):
                angles = zip(SunAngles.__struct_fields__, map(float, word.split(":")[1:]), strict=False)
                return converted_value(SunAngles, said, dict(angles)).map(lambda sun: Capture(light=Light.SUN, sun=sun))
            case str() if word in WORDS:
                return Ok(WORDS[word])
            case str() if SKY.fullmatch(part.strip()) and not get_close_matches(word, WORDS, cutoff=0.8):
                return Ok(Capture(light=part.strip()))
            case _:
                return Error(
                    Fault.of(
                        Reason.OUTSIDE,
                        f"#{text}",
                        part.strip(),
                        member=f"80cm across, 600dpi of a scan, 812,1040,3120,1052=30cm between two pixels, sun:35:60, a photographed sky, or {', '.join(WORDS)}",
                    )
                )

    parts = filter(str.strip, re.findall(r"(?:[\d.\s]+,){3}[\d.\s]+=[^,]*|[^,]+", text))
    return completed(map(read, parts)).map(lambda held: layered(Capture(), *reversed(held)))


def pictures(files: Iterable[Path], /) -> tuple[Path, ...]:
    """Pictures and clips in the order a person counts them, each once where a camera wrote it twice."""
    shown = (file for file in files if file.suffix.lower() in STILLS | SUFFIXES | Clip.suffixes and not file.name.startswith("."))
    return tuple(sorted(distinct(shown), key=lambda file: (counted(file.stem), file.name)))


def pictured(lookup: Lookup, place: Place, /) -> tuple[Outcome[Subject], ...]:
    """Recognizes a picture or a clip, or a folder that holds some, as pictures of one thing."""
    return (captured(lookup, place, (Capture() if place.path.is_dir() else Capture(file=place.path.name),)),) if pictures(place.files) else ()


def captured(lookup: Lookup, place: Place, rows: tuple[Capture, ...], /) -> Outcome[Subject]:
    """Reads the pictures some rows name beside a place, each row over what a person says of them all. One that a pattern finds and nothing reads is left out as long as another is left, and one a row names stops them all."""
    folder, name = nearest_folder(place.path), f"{place.path.parent.name}/{place.path.name}"

    def gathered(said: Capture, /) -> Outcome[Subject]:
        stated = tuple(layered(row, said, Capture(width=lookup.width, provenance=Provenance(specimen=name, input=name))) for row in rows)
        apart = frozenset(folder / row.file for row in rows)
        found = tuple((read(capture, folder, lookup.cache), (folder / row.file).exists() or not has_magic(row.file)) for row in stated for capture in spread(lookup, folder, row, apart))
        omitted = tuple(fault.message for outcome, named in found if isinstance(outcome, Error) and not named for fault in outcome.error)
        kept = tuple(outcome for outcome, named in found if named or isinstance(outcome, Ok))
        return accumulated(kept or (outcome for outcome, _ in found)).map(partial(subject, omitted))

    def subject(omitted: tuple[str, ...], read: tuple[tuple[Capture, Capture, tuple[Frame, ...]], ...], /) -> Subject:
        taken, aside = metered(read, lambda row: row[1].bias, lambda row: (row[1].names, row[1].place, row[1].specimen, row[1].width))
        shown = tuple((capture.names, capture.index, capture.time) for _, capture, _ in taken)
        origin = Provenance.agreed(*(capture.provenance for _, capture, _ in taken))
        exposures = {"exposures": f"metered, with {', '.join(Path(capture.file).name for _, capture, _ in aside)} set aside"} if aside else {}

        def piece(at: int, capture: Capture, held: tuple[Frame, ...], /) -> tuple[tuple[Frame, Path], ...]:
            file, nth = Path(capture.file), shown[:at].count(shown[at]) if capture.place is None else capture.place
            return tuple((copy.replace(frame, specimen=capture.specimen.replace("*", file.stem) or origin.specimen, place=nth), file) for frame in held)

        def stated(said: Capture, frame: Frame, /) -> tuple[str, str, object]:
            """States a picture by what a person, a manifest and its name say, with the content of its sky and what its card reads in place of their files."""
            plain = msgspec.to_builtins(copy.replace(said, file="*", light=frame.light, specimen="", provenance=Provenance(), card=None), order="deterministic")
            return frame.source, frame.specimen, (plain, frame.white, tuple(sky.file for sky in (frame.rig.sky,) if isinstance(sky, PhotographedSky)))

        pieces = tuple(piece(at, capture, held) for at, (_, capture, held) in enumerate(taken))
        frames = tuple(chain.from_iterable(pieces))
        return Subject(
            name=name,
            word=place.word,
            source=Evidence(
                frames=frames,
                identity=content_hash(Capture, sorted({frame.source for frame, _ in frames})).hex(),
                provenance=copy.replace(origin, settings={**origin.settings, **exposures}),
                said=tuple(stated(said, held[0][0]) for (said, _, _), held in zip(taken, pieces, strict=True)),
                omitted=omitted,
            ),
            medium=lookup.medium,
            folder=folder,
            thickness=next((capture.thickness for _, capture, _ in taken if capture.thickness), None),
        )

    return told(place.said).bind(gathered)


def spread(lookup: Lookup, folder: Path, row: Capture, apart: frozenset[Path], /) -> tuple[Capture, ...]:
    """Finds the pictures of a row, a pattern standing for all no other row names, with what their names tell: the moments of a clip by their numbers, or a view and a light, `hand-raking-2.jpg`. A pattern that matches nothing gives itself, for the fault of reading it."""
    named = folder / row.file
    matches = (named,) if named.exists() or Path(row.file).is_absolute() else pictures(folder.glob(row.file)) or (named,)
    found = tuple(file for file in matches if file not in apart - {named})
    views, rate = () if lookup.medium is None else lookup.medium.views, row.rate or lookup.rate
    match numbered(file.stem if file.suffix.lower() not in Clip.suffixes else "" for file in found):
        case (first, *_, last) as numbers if rate is not None or (views and all(view.shot.rate for view in views) and last - first == len(numbers) - 1):
            whole = copy.replace(row, rate=rate, specimen=row.specimen.replace("*", found[0].stem))
            return tuple(copy.replace(whole, file=str(file), index=number - first) for file, number in zip(found, numbers, strict=True))
        case _:
            names = {"-".join(condition.names): condition for condition in (*STANDARD, *(condition for view in views for condition in taken_in(view)))}
            called = (names.get(re.sub(r"-(place)?\d+$", "", re.sub(r"[\s_]+", "-", file.stem.casefold())), Conditions()) for file in found)
            return tuple(copy.replace(layered(row, condition), file=str(file)) for file, condition in zip(found, called, strict=True))


def read(capture: Capture, folder: Path, cache: Path, /) -> Outcome[tuple[Capture, Capture, tuple[Frame, ...]]]:
    """Reads the frames a file shows, keeping no picture, behind what is said of it and that completed by its header. Raw and HEIC photographs are developed into the cache and known by the file the camera wrote, and skies are fetched there."""

    def framed(known: Capture, size: tuple[int, int], /) -> Outcome[tuple[Capture, Frame]]:
        exposed = Ok(known.white) if known.card is None else known.card.white(folder / (known.card.file or known.file))
        return combined(known.lit(folder, cache), exposed, file_hash(Path(capture.file))).map(
            lambda lit, white, digest: (lit, copy.replace(Frame.of(Side.REFERENCE, copy.replace(lit, white=white), size), source=digest.hex(), content=digest.hex()))
        )

    def played(clip: Clip, held: Capture, frame: Frame, /) -> Outcome[tuple[Capture, tuple[Frame, ...]]]:
        """Parts a clip into its pictures by the times the file has, a lone one staying the still it is."""
        rate = frame.rate or (held.rate or 1.0) * (len(clip.times) > 1)
        widths = Ok((frame.width,) * len(clip.times)) if held.closes is None or Factor.WIDTH in frame.unknown else clip.spans(frame.width, held.closes)

        def moments(hashes: tuple[bytes, ...], spans: tuple[float, ...], /) -> tuple[Frame, ...]:
            rows = enumerate(zip(clip.times, hashes, spans, strict=True))
            return tuple(copy.replace(frame, index=index, time=frame.time + time, rate=rate, content=digest.hex(), width=width) for index, (time, digest, width) in rows)

        return combined(hashes_of(clip), widths).map(moments).map(lambda frames: (held, frames))

    def toned(held: Capture, frames: tuple[Frame, ...], /) -> Outcome[tuple[Capture, tuple[Frame, ...]]]:
        """Finds the tint of a recorded picture that holds no color, over five pictures of a clip."""
        if not held.provenance.route.recorded:
            return Ok((held, frames))
        size, whole = (frames[0].columns, frames[0].rows), frames[0].native
        small = tuple(max(1, count * 512 // max(*size, 512)) for count in size)
        parts = (Part(path=Path(held.file), picture=frame.index, region=whole, size=(small[0], small[1])) for frame in frames[:: len(frames) // 5 + 1])
        seen = read_parts(parts, lambda _, codes: Ok(codes.reshape(-1, 3)), clip=clip_of).map(lambda codes: gray_tint(numpy.concatenate(codes)))
        return seen.map(lambda gray: (held, tuple(copy.replace(frame, gray=gray) for frame in frames)))

    def shown(file: Path, /) -> Outcome[tuple[Capture, tuple[Frame, ...]]]:
        held = copy.replace(capture, file=str(file))
        if file.suffix.lower() in Clip.suffixes:
            return clip_of(file).bind(lambda clip: framed(headed(held, clip), clip.size).bind(lambda row: played(clip, *row)))
        return Photograph.read(file).bind(lambda photo: framed(headed(held, photo), photo.size)).map(lambda row: (row[0], (row[1],)))

    return developed(Path(capture.file), cache / "photos").bind(shown).bind(lambda row: toned(*row)).map(lambda row: (capture, *row))


def headed(held: Capture, file: Photograph | Clip, /) -> Capture:
    """Completes what is said of a file by its header. A clip has the cadence its times were written at. A lens and its focus only guess a width, and a resolution tells one of a scan alone, as programs write it into any file."""
    camera = file.camera.name
    if isinstance(file, Clip):
        origin = Provenance(route=Route.PHOTOGRAPH if camera else Route.PICTURE, producer=camera, output_transform=file.profile or "untagged, shown as sRGB")
        return layered(Capture(rate=file.rate), held, Capture(provenance=origin))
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
    header = Capture(width=scanned, distance=file.focus, bias=file.bias if file.bracketed else None, standpoint=Standpoint.of(file), provenance=origin)
    return layered(held, header).over(Conditions(width=file.width, estimated=frozenset({Factor.WIDTH})))


def visited[T](frames: Iterable[tuple[Frame, Path]], use: Callable[[int, Codes], Outcome[T]], /) -> Outcome[tuple[T, ...]]:
    """Hands over what each frame shows of its source, at its size, in its light and without color where it is shown so, with its number, holding one picture at a time."""
    parts = (Part(path=source, picture=frame.index, region=frame.native, size=(frame.columns, frame.rows), gain=frame.gain, gray=frame.gray) for frame, source in frames)
    return read_parts(parts, use, clip=clip_of)


def displayed(frame: Frame, source: Path, /) -> Outcome[Codes]:
    """Reads the part of its source a frame shows."""
    return visited(((frame, source),), lambda _, codes: Ok(codes)).map(lambda held: held[0])
