"""Pictures of one thing: what a manifest, a person, a file name and a header say of each, laid over each other and read once into frames."""

from collections.abc import Callable, Iterable, Mapping
import copy
from difflib import get_close_matches
from functools import cache, partial
from glob import has_magic
from itertools import chain
from pathlib import Path
import re
from typing import Final, override

from cyclopts.types import PositiveFloat
from expression import Error, Ok
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.lighting_design.rigs.skies import PhotographedSky
from rasm.mahak.rubric.media import Medium
from rasm.mahak.subjects.sources import Evidence, Lookup, Place, Provenance, Route, Subject
from rasm.mahak.views.frames import Conditions, Factor, Frame, Ruler, Side, STANDARD_LIGHTS, standard_frames, view_conditions
from rasm.mahak.views.lights import Light, SKY_PATTERN, Standpoint, SunAngles
from rasm.mahak.views.shots import Channel, View
from rasm.rasters.analysis.metering import gray_tint
from rasm.rasters.files.clips import Clip, Crop, read_crops
from rasm.rasters.files.exif import Photograph
from rasm.rasters.files.formats import Format
from rasm.rasters.files.photos import cached_photo, RAW_HEIF_SUFFIXES, split_exposure_brackets, without_companion_files
from rasm.records.faults import accumulated, combined, completed, converted_value, Fault, Outcome, Reason
from rasm.records.fields import Name, Positive
from rasm.records.files import nearest_folder
from rasm.records.hashes import content_hash, file_hash
from rasm.records.names import counted, numbered
from rasm.records.structs import layered

# --- [TYPES] ----------------------------------------------------------------------------

type Codes = NDArray[numpy.uint8]


class Capture(Conditions, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """All that is said of a picture, a clip or one numbered frame, by whoever says it, or of every file a pattern names.

    A `*` in its `specimen` stands for the name of each file, so that each shows a piece of its own. Pictures of one view
    without a `place` count up in their order. `closes` is the meters a clip that comes nearer spans at its end, `bias` the
    stops a camera set it apart by in a row of exposures.
    """

    file: Name = "*"
    place: int | None = None
    closes: Positive | None = None
    bias: float | None = None
    provenance: Provenance = Provenance()


class ListedShot(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """A standard view and its manifest entry, dimensions and duration."""

    capture: Capture
    pixels: tuple[int, int]
    seconds: float | None = None

    @override
    def __str__(self) -> str:
        lasts = f"{self.seconds:g} s long" if self.seconds is not None else ""
        return f"{self.capture.file}: {', '.join(filter(None, (Frame.from_conditions(Side.CANDIDATE, self.capture, self.pixels).description, lasts)))}"


# --- [VALUES] ---------------------------------------------------------------------------

MANIFEST: Final = "captures.json"
STILLS: Final = frozenset(suffix for row in Format.readable() for suffix in row.suffixes) - Clip.suffixes - RAW_HEIF_SUFFIXES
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
    """List the standard views of a medium as capture entries.

    Args:
        medium: What the pictures are graded as.
        thickness: Meters light from behind crosses in the substance, which adds its views in that light.

    Returns:
        One entry for each still and each clip, its file named for what it shows.
    """

    def listed(frame: Frame, /) -> ListedShot:
        silent = {*frame.unknown, "index", "time", "slope", "slowdown"}
        held = {name: value for name in Capture.__struct_fields__ if name not in silent and (value := getattr(frame, name, None)) is not None}
        file = f"{copy.replace(frame, rate=0.0).match_label}.{'mov' if frame.is_clip else 'png'}"
        return ListedShot(capture=msgspec.convert({**held, "file": file, "rig": frame.rig if frame.light else None}, Capture), pixels=(frame.columns, frame.rows), seconds=frame.shot.seconds or None)

    return tuple(listed(frame) for frame in standard_frames(Side.CANDIDATE, medium.views, thickness=thickness) if frame.index == 0)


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
            case str() if SKY_PATTERN.fullmatch(part.strip()) and not get_close_matches(word, WORDS, cutoff=0.8):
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
    shown = (file for file in files if file.suffix.lower() in STILLS | RAW_HEIF_SUFFIXES | Clip.suffixes and not file.name.startswith("."))
    return tuple(sorted(without_companion_files(shown), key=lambda file: (counted(file.stem), file.name)))


def pictured(lookup: Lookup, place: Place, /) -> tuple[Outcome[Subject], ...]:
    """Recognizes a picture or a clip, or a folder that holds some, as pictures of one thing."""
    return (captured(lookup, place, (Capture() if place.path.is_dir() else Capture(file=place.path.name),)),) if pictures(place.files) else ()


def captured(lookup: Lookup, place: Place, rows: tuple[Capture, ...], /) -> Outcome[Subject]:
    """Reads the pictures some rows name beside a place, each row over what a person says of them all. One that a pattern finds and nothing reads is left out as long as another is left, and one a row names stops them all."""
    folder, name = nearest_folder(place.path), f"{place.path.parent.name}/{place.path.name}"

    def gathered(said: Capture, /) -> Outcome[Subject]:
        usual = Capture(provenance=lookup.provenance), said, Capture(width=lookup.width, provenance=Provenance(specimen=name, input=name))
        apart = frozenset(folder / row.file for row in rows)
        found = tuple((read(own, folder, lookup.cache), (folder / row.file).exists() or not has_magic(row.file)) for row in rows for own in spread(lookup, folder, layered(row, *usual), apart))
        omitted = tuple(fault.message for outcome, named in found if isinstance(outcome, Error) and not named for fault in outcome.error)
        kept = tuple(outcome for outcome, named in found if named or isinstance(outcome, Ok))
        return accumulated(kept or (outcome for outcome, _ in found)).map(partial(subject, omitted))

    def subject(omitted: tuple[str, ...], read: tuple[tuple[Capture, tuple[Frame, ...], object], ...], /) -> Subject:
        taken, aside = split_exposure_brackets(read, lambda row: row[0].bias, lambda row: (row[0].names, row[0].place, row[0].specimen, row[0].width))
        shown = tuple((capture.names, capture.index, capture.time) for capture, *_ in taken)
        origin = Provenance.agreed(*(capture.provenance for capture, *_ in taken))
        exposures = {"exposures": f"middle exposure of each bracket, with {', '.join(Path(capture.file).name for capture, *_ in aside)} set aside"} if aside else {}

        def piece(at: int, capture: Capture, held: tuple[Frame, ...], /) -> tuple[tuple[Frame, Path], ...]:
            file, nth = Path(capture.file), shown[:at].count(shown[at]) if capture.place is None else capture.place
            return tuple((copy.replace(frame, specimen=capture.specimen.replace("*", file.stem) or origin.specimen, place=nth), file) for frame in held)

        pieces = tuple(piece(at, capture, held) for at, (capture, held, _) in enumerate(taken))
        frames = tuple(chain.from_iterable(pieces))
        source = Evidence(
            frames=frames,
            identity=content_hash(Capture, sorted({frame.source for frame, _ in frames})).hex(),
            provenance=copy.replace(origin, settings={**origin.settings, **exposures}),
            said=tuple((first.source, first.specimen, said) for (_, _, said), ((first, _), *_) in zip(taken, pieces, strict=True)),
            omitted=omitted,
        )
        thickness = next((capture.thickness for capture, *_ in taken if capture.thickness is not None), None)
        return Subject(name=name, word=place.word, source=source, medium=lookup.medium, folder=folder, thickness=thickness)

    return told(place.said).bind(gathered)


def spread(lookup: Lookup, folder: Path, row: Capture, apart: frozenset[Path], /) -> tuple[Capture, ...]:
    """Finds the pictures of a row, a pattern standing for all no other row names, with what their names tell: the moments of a clip by their numbers, or a view and a light, `hand-raking-2.jpg`. A pattern that matches nothing gives itself, for the fault of reading it."""
    named = folder / row.file
    matches = (named,) if named.exists() or Path(row.file).is_absolute() else pictures(folder.glob(row.file)) or (named,)
    found = tuple(file for file in matches if file not in apart - {named})
    views, rate = () if lookup.medium is None else lookup.medium.views, row.rate or lookup.rate
    match numbered("" if Clip.plays(file) else file.stem for file in found):
        case (first, *_, last) as numbers if rate is not None or (views and all(view.shot.rate for view in views) and last - first == len(numbers) - 1):
            whole = copy.replace(row, rate=rate, specimen=row.specimen.replace("*", found[0].stem))
            return tuple(copy.replace(whole, file=str(file), index=number - first) for file, number in zip(found, numbers, strict=True))
        case _:
            names = {"-".join(condition.names): condition for condition in (*STANDARD_LIGHTS, *(condition for view in views for condition in view_conditions(view)))}
            called = (names.get(re.sub(r"-(place)?\d+$", "", re.sub(r"[\s_]+", "-", file.stem.casefold())), Conditions()) for file in found)
            return tuple(copy.replace(layered(row, condition), file=str(file)) for file, condition in zip(found, called, strict=True))


def read(capture: Capture, folder: Path, cache: Path, /) -> Outcome[tuple[Capture, tuple[Frame, ...], object]]:
    """Reads what a file shows, keeping no picture. Raw and HEIC photographs are developed into the cache and known by the file the camera wrote, and skies are fetched there.

    Returns:
        The capture with its header, its frames and the conditions that identify the comparison, including white and the content of its sky.
    """

    def shown(file: Path, /) -> Outcome[tuple[Capture, tuple[Frame, ...], object]]:
        header = clip_of(file) if Clip.plays(file) else Photograph.read(file)
        return header.bind(lambda held: framed(held, headed(copy.replace(capture, file=str(file)), held)))

    def framed(header: Photograph | Clip, known: Capture, /) -> Outcome[tuple[Capture, tuple[Frame, ...], object]]:
        def begun(lit: Capture, digest: bytes, /) -> Outcome[tuple[Capture, tuple[Frame, ...], object]]:
            """White identifies exposure by value. An explicit unit white also distinguishes fixed exposure from automatic matching."""
            frame = copy.replace(Frame.from_conditions(Side.REFERENCE, lit, header.size), source=digest.hex(), content=digest.hex())
            unit = capture.white if capture.white == (1.0, 1.0, 1.0) else None
            plain = msgspec.to_builtins(copy.replace(capture, file="*", light=frame.light, white=unit, specimen="", provenance=Provenance()), order="deterministic")
            said = plain, frame.white, tuple(sky.file for sky in (frame.rig.sky,) if isinstance(sky, PhotographedSky))
            return played(header, lit, frame).bind(partial(toned, lit)).map(lambda frames: (lit, frames, said))

        return combined(known.resolve_lighting(folder, cache), file_hash(Path(capture.file))).bind(begun)

    def played(header: Photograph | Clip, held: Capture, frame: Frame, /) -> Outcome[tuple[Frame, ...]]:
        """Parts a clip into its pictures by the times the file has, a lone one staying the still it is."""
        if not isinstance(header, Clip):
            return Ok((frame,))
        rate = frame.rate or (held.rate or 1.0) * (len(header.times) > 1)
        widths = Ok((frame.width,) * len(header.times)) if held.closes is None or Factor.WIDTH in frame.unknown else header.spans(frame.width, held.closes)
        return combined(hashes_of(header), widths).map(
            lambda hashes, spans: tuple(
                copy.replace(frame, index=index, time=frame.time + time, rate=rate, content=digest.hex(), width=width)
                for index, (time, digest, width) in enumerate(zip(header.times, hashes, spans, strict=True))
            )
        )

    def toned(held: Capture, frames: tuple[Frame, ...], /) -> Outcome[tuple[Frame, ...]]:
        """Finds the tint of a monochrome photograph or scan."""
        if not held.provenance.route.recorded:
            return Ok(frames)
        few = frames[:: len(frames) // 5 + 1]
        parts = (Crop(path=Path(held.file), picture=frame.index, region=frame.source_bounds, size=(min(frame.columns, 512), min(frame.rows, 512))) for frame in few)
        seen = read_crops(parts, lambda _, codes: Ok(codes.reshape(-1, 3)), clip=clip_of).map(lambda codes: gray_tint(numpy.concatenate(codes)))
        return seen.map(lambda gray: tuple(copy.replace(frame, gray=gray) for frame in frames))

    return cached_photo(Path(capture.file), cache / "photos").bind(shown)


def headed(held: Capture, file: Photograph | Clip, /) -> Capture:
    """Completes what is said of a file by its header. A clip has the cadence its times were written at. A lens and its focus only guess a width, and a resolution tells one of a scan alone, as programs write it into any file."""
    camera = file.camera.name
    if isinstance(file, Clip):
        origin = Provenance(route=Route.PHOTOGRAPH if camera else Route.PICTURE, producer=camera, output_transform=file.profile or "untagged, shown as sRGB")
        return layered(Capture(rate=file.rate), held, Capture(provenance=origin))
    said = next((route for told, route in ((file.exposure_time, Route.PHOTOGRAPH), (file.scanned, Route.SCAN)) if told is not None and camera), Route.PICTURE)
    across, raw = file.scanned or 0.0, Path(Path(held.file).stem).suffix.lower()
    notes = (across > 0.0, "resolution", f"{UNITS['in'] * (file.density or 0.0):.0f} dpi spans {across:.3g} m"), (raw in RAW_HEIF_SUFFIXES, "developed from", raw)
    origin = Provenance(
        route=said,
        producer=camera or file.software,
        renderer=file.software,
        output_transform=file.profile or f"untagged, shown as {'linear Rec.709' if file.linear else 'sRGB'}",
        settings={**file.settings, **{name: text for holds, name, text in notes if holds}},
    )
    scanned = file.scanned if layered(held.provenance, origin).route is Route.SCAN else None
    header = Capture(width=scanned, distance=file.focus, bias=file.bias if file.bracketed else None, standpoint=Standpoint.from_photograph(file), provenance=origin)
    return layered(held, header).with_defaults(Conditions(width=file.width, estimated=frozenset({Factor.WIDTH})))


def visited[T](frames: Iterable[tuple[Frame, Path]], use: Callable[[int, Codes], Outcome[T]], /) -> Outcome[tuple[T, ...]]:
    """Hands over what each frame shows of its source, at its size, in its light and without color where it is shown so, with its number, holding one picture at a time."""
    parts = (Crop(path=source, picture=frame.index, region=frame.source_bounds, size=(frame.columns, frame.rows), gain=frame.gain, gray=frame.gray) for frame, source in frames)
    return read_crops(parts, use, clip=clip_of)


def displayed(frame: Frame, source: Path, /) -> Outcome[Codes]:
    """Reads the part of its source a frame shows."""
    return visited(((frame, source),), lambda _, codes: Ok(codes)).map(lambda held: held[0])
