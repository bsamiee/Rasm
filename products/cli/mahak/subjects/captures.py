"""Captured stills, clips, manifests, `#` specifiers, and raster frame reading."""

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
from rasm.mahak.subjects.sources import Evidence, Lookup, Place, Provenance, Route, Subject, SubjectSpec
from rasm.mahak.views.frames import Conditions, Factor, Frame, Ruler, Side, standard_frames, STANDARD_LIGHTS, view_conditions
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
from rasm.records.iterables import grouped
from rasm.records.names import counted, numbered
from rasm.records.structs import layered

# --- [TYPES] ----------------------------------------------------------------------------

type ImageCodes = NDArray[numpy.uint8]


class Capture(Conditions, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """A missing place numbers repeated exposures in capture order."""

    file: Name = "*"
    place: int | None = None
    closes: Positive | None = None
    bias: float | None = None
    provenance: Provenance = Provenance()


class Entry(SubjectSpec, frozen=True, kw_only=True):
    """Relative paths start at the manifest directory."""

    candidate: str = ""
    provenance: Provenance = Provenance()
    captures: tuple[Capture, ...] = ()
    source: str = ""


class _ListedShot(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    capture: Capture
    pixels: tuple[int, int]
    seconds: float | None = None

    @override
    def __str__(self) -> str:
        lasts = f"{self.seconds:g} s long" if self.seconds is not None else ""
        return f"{self.capture.file}: {', '.join(filter(None, (Frame.from_conditions(Side.CANDIDATE, self.capture, self.pixels).description, lasts)))}"


# --- [VALUES] ---------------------------------------------------------------------------

CAPTURE_MANIFEST: Final = "captures.json"
STILL_SUFFIXES: Final = frozenset(suffix for row in Format.readable() for suffix in row.suffixes) - Clip.suffixes - RAW_HEIF_SUFFIXES
_LENGTH_UNITS: Final[Mapping[str, float]] = {"": 1.0, "m": 1.0, "cm": 0.01, "mm": 0.001, "in": 0.0254}
_SPECIFIER_WORDS: Final[Mapping[str, Capture]] = {
    **{str(route): Capture(provenance=Provenance(route=route)) for route in (Route.PHOTOGRAPH, Route.SCAN, Route.RENDER, Route.APPROXIMATED, Route.PROCEDURAL)},
    **{str(light): Capture(light=light) for light in Light},
    **{str(view): Capture(view=view) for view in View},
    **{str(channel): Capture(channel=channel) for channel in Channel},
    "upright": Capture(slope=90.0),
    "pieces": Capture(specimen="*"),
}

# --- [OPERATIONS] -----------------------------------------------------------------------

_read_clip = cache(Clip.read)
_clip_hashes = cache(Clip.hashes)


def shots(medium: Medium, /, *, thickness: PositiveFloat | None = None) -> tuple[_ListedShot, ...]:
    """List the standard views of a medium as capture entries.

    Args:
        medium: What the pictures are graded as.
        thickness: Meters light from behind crosses in the substance, which adds its views in that light.

    Returns:
        One entry for each still and each clip, its file named for what it shows.
    """

    def format_shot(frame: Frame, /) -> _ListedShot:
        silent = {*frame.unknown, "index", "time", "slope", "slowdown"}
        held = {name: value for name in Capture.__struct_fields__ if name not in silent and (value := getattr(frame, name, None)) is not None}
        file = f"{copy.replace(frame, rate=0.0).match_label}.{'mov' if frame.is_clip else 'png'}"
        return _ListedShot(capture=msgspec.convert({**held, "file": file, "rig": frame.rig if frame.light else None}, Capture), pixels=frame.size, seconds=frame.shot.seconds or None)

    return tuple(format_shot(frame) for frame in standard_frames(Side.CANDIDATE, medium.views, thickness=thickness) if frame.index == 0)


def parse_specifiers(text: str, /) -> Outcome[Capture]:
    """Parses comma-separated `#` specifiers (width, DPI, pixel ruler, solar angles, sky, or keywords)."""
    pixel, size = r"(\d*\.?\d+)", r"((?=[\d.]*[1-9])\d*\.?\d+)"
    length = re.compile(rf"(?:{pixel},{pixel},{pixel},{pixel}=)?{size}(dpi|{'|'.join(filter(None, _LENGTH_UNITS))}|)")

    def parse_token(part: str, /) -> Outcome[Capture]:
        word, said = re.sub(r"\s+", "", part).casefold(), f"#{part.strip()}"
        match found.groups() if (found := length.fullmatch(word)) else word:
            case (None, *_, dots, "dpi"):
                return Ok(Capture(width=Ruler(ends=((0.0, 0.0), (float(dots), 0.0)), meters=_LENGTH_UNITS["in"]), provenance=Provenance(route=Route.SCAN)))
            case (None, *_, across, unit):
                return Ok(Capture(width=float(across) * _LENGTH_UNITS[unit]))
            case (left, top, right, bottom, between, unit) if unit in _LENGTH_UNITS:
                ruler = catch(Ruler, exception=ValueError)(ends=((float(left), float(top)), (float(right), float(bottom))), meters=float(between) * _LENGTH_UNITS[unit])
                return ruler.map(lambda held: Capture(width=held)).map_error(partial(Fault.of, Reason.INVALID, said))
            case str() if re.fullmatch(r"sun(:-?\d*\.?\d+){1,3}", word):
                angles = zip(SunAngles.__struct_fields__, map(float, word.split(":")[1:]), strict=False)
                return converted_value(SunAngles, said, dict(angles)).map(lambda sun: Capture(light=Light.SUN, sun=sun))
            case str() if word in _SPECIFIER_WORDS:
                return Ok(_SPECIFIER_WORDS[word])
            case str() if SKY_PATTERN.fullmatch(part.strip()) and not get_close_matches(word, _SPECIFIER_WORDS, cutoff=0.8):
                return Ok(Capture(light=part.strip()))
            case _:
                return Error(
                    Fault.of(
                        Reason.OUTSIDE,
                        f"#{text}",
                        part.strip(),
                        member=f"80cm across, 600dpi of a scan, 812,1040,3120,1052=30cm between two pixels, sun:35:60, a photographed sky, or {', '.join(_SPECIFIER_WORDS)}",
                    )
                )

    parts = filter(str.strip, re.findall(r"(?:[\d.\s]+,){3}[\d.\s]+=[^,]*|[^,]+", text))
    return completed(map(parse_token, parts)).map(lambda held: layered(Capture(), *reversed(held)))


def media_files(files: Iterable[Path], /) -> tuple[Path, ...]:
    """Naturally sorted image and clip files, deduplicating camera RAW/JPEG companion pairs."""
    formats = STILL_SUFFIXES | RAW_HEIF_SUFFIXES | Clip.suffixes
    shown = (file for file in files if file.suffix.lower() in formats and not file.name.startswith("."))
    return tuple(sorted(without_companion_files(shown), key=lambda file: (counted(file.stem), file.name)))


def recognize_media(lookup: Lookup, place: Place, /) -> tuple[Outcome[Subject], ...]:
    """Recognizes a single media file or a directory of media files as one captured subject."""
    if not media_files(place.files):
        return ()
    capture = Capture() if place.path.is_dir() else Capture(file=place.path.name)
    return (load_captures(lookup, place, (capture,)),)


def load_captures(lookup: Lookup, place: Place, rows: tuple[Capture, ...], /) -> Outcome[Subject]:
    """Reads capture entries relative to `place`, omitting unreadable glob matches while other files succeed."""
    folder, name = nearest_folder(place.path), f"{place.path.parent.name}/{place.path.name}"

    def read(said: Capture, /) -> Outcome[Subject]:
        usual = Capture(provenance=lookup.provenance), said, Capture(width=lookup.width, provenance=Provenance(specimen=name, input=name))
        explicit = frozenset(folder / row.file for row in rows)
        entries = ((row, not has_magic(row.file) or (folder / row.file).exists()) for row in rows)
        found = tuple((_load_capture(own, folder, lookup.cache), named) for row, named in entries for own in _expand_capture(lookup, folder, layered(row, *usual), explicit))
        omitted = tuple(fault.message for outcome, named in found if isinstance(outcome, Error) and not named for fault in outcome.error)
        kept = tuple(outcome for outcome, named in found if named or isinstance(outcome, Ok))
        return accumulated(kept or (outcome for outcome, _ in found)).map(partial(subject, omitted))

    def subject(omitted: tuple[str, ...], loaded: tuple[tuple[Capture, tuple[Frame, ...], object], ...], /) -> Subject:
        taken, aside = split_exposure_brackets(loaded, lambda row: row[0].bias, lambda row: (row[0].names, row[0].place, row[0].specimen, row[0].width))
        repeated = grouped(((capture.names, capture.index, capture.time), at) for at, (capture, *_) in enumerate(taken))
        places = {at: nth for positions in repeated.values() for nth, at in enumerate(positions)}
        origin = Provenance.common(*(capture.provenance for capture, *_ in taken))
        exposures = {"exposures": f"middle exposure of each bracket, with {', '.join(Path(capture.file).name for capture, *_ in aside)} set aside"} if aside else {}

        def assign_piece(at: int, capture: Capture, held: tuple[Frame, ...], /) -> tuple[tuple[Frame, Path], ...]:
            file, nth = Path(capture.file), places[at] if capture.place is None else capture.place
            return tuple((copy.replace(frame, specimen=capture.specimen.replace("*", file.stem) or origin.specimen, place=nth), file) for frame in held)

        pieces = tuple(assign_piece(at, capture, held) for at, (capture, held, _) in enumerate(taken))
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

    return parse_specifiers(place.said).bind(read)


def _expand_capture(lookup: Lookup, folder: Path, row: Capture, explicit: frozenset[Path], /) -> tuple[Capture, ...]:
    named = folder / row.file
    matches = (named,) if named.exists() or Path(row.file).is_absolute() else media_files(folder.glob(row.file)) or (named,)
    found = tuple(file for file in matches if file == named or file not in explicit)
    views, rate = () if lookup.medium is None else lookup.medium.views, row.rate or lookup.rate
    match numbered("" if Clip.plays(file) else file.stem for file in found):
        case (first, *_, last) as numbers if rate is not None or (views and all(view.shot.rate for view in views) and last - first == len(numbers) - 1):
            whole = copy.replace(row, rate=rate, specimen=row.specimen.replace("*", found[0].stem))
            return tuple(copy.replace(whole, file=str(file), index=number - first) for file, number in zip(found, numbers, strict=True))
        case _:
            names = {"-".join(condition.names): condition for condition in (*STANDARD_LIGHTS, *(condition for view in views for condition in view_conditions(view)))}
            called = (names.get(re.sub(r"-(place)?\d+$", "", re.sub(r"[\s_]+", "-", file.stem.casefold())), Conditions()) for file in found)
            return tuple(copy.replace(layered(row, condition), file=str(file)) for file, condition in zip(found, called, strict=True))


def _load_capture(capture: Capture, folder: Path, cache_dir: Path, /) -> Outcome[tuple[Capture, tuple[Frame, ...], object]]:
    def inspect(file: Path, /) -> Outcome[tuple[Capture, tuple[Frame, ...], object]]:
        header: Outcome[Photograph | Clip] = _read_clip(file) if Clip.plays(file) else Photograph.read(file)
        return header.bind(partial(frames_from, file))

    def frames_from(file: Path, header: Photograph | Clip, /) -> Outcome[tuple[Capture, tuple[Frame, ...], object]]:
        known = _merge_header(copy.replace(capture, file=str(file)), header)

        def finish(resolved: Capture, digest: bytes, /) -> Outcome[tuple[Capture, tuple[Frame, ...], object]]:
            source = digest.hex()
            frame = copy.replace(Frame.from_conditions(Side.REFERENCE, resolved, header.size), source=source, content=source)
            unit = capture.white if capture.white == (1.0, 1.0, 1.0) else None
            plain = msgspec.to_builtins(copy.replace(capture, file="*", light=frame.light, white=unit, specimen="", provenance=Provenance()), order="deterministic")
            said = plain, frame.white, tuple(sky.file for sky in (frame.rig.sky,) if isinstance(sky, PhotographedSky))
            return expand_clip(header, resolved, frame).bind(partial(detect_tint, resolved)).map(lambda frames: (resolved, frames, said))

        return combined(known.resolve_lighting(folder, cache_dir), file_hash(Path(capture.file))).bind(finish)

    def expand_clip(header: Photograph | Clip, held: Capture, frame: Frame, /) -> Outcome[tuple[Frame, ...]]:
        match header:
            case Clip(times=times):
                rate = frame.rate or (held.rate or 1.0) * (len(times) > 1)
                widths = Ok((frame.width,) * len(times)) if held.closes is None or Factor.WIDTH in frame.unknown else header.spans(frame.width, held.closes)
                return combined(_clip_hashes(header), widths).map(
                    lambda hashes, spans: tuple(
                        copy.replace(frame, index=index, time=frame.time + time, rate=rate, content=digest.hex(), width=width)
                        for index, (time, digest, width) in enumerate(zip(times, hashes, spans, strict=True))
                    )
                )
            case _:
                return Ok((frame,))

    def detect_tint(held: Capture, frames: tuple[Frame, ...], /) -> Outcome[tuple[Frame, ...]]:
        if not held.provenance.route.recorded:
            return Ok(frames)
        few = frames[:: len(frames) // 5 + 1]
        parts = (Crop(path=Path(held.file), picture=frame.index, region=frame.source_bounds, size=(min(frame.columns, 512), min(frame.rows, 512))) for frame in few)
        seen = read_crops(parts, lambda _, codes: Ok(codes.reshape(-1, 3)), clip=_read_clip).map(lambda codes: gray_tint(numpy.concatenate(codes)))
        return seen.map(lambda gray: tuple(copy.replace(frame, gray=gray) for frame in frames))

    return cached_photo(Path(capture.file), cache_dir / "photos").bind(inspect)


def _merge_header(held: Capture, file: Photograph | Clip, /) -> Capture:
    camera = file.camera.name
    match file:
        case Clip():
            origin = Provenance(route=Route.PHOTOGRAPH if camera else Route.PICTURE, producer=camera, output_transform=file.profile or "untagged, shown as sRGB")
            return layered(Capture(rate=file.rate), held, Capture(provenance=origin))
        case Photograph():
            said = next((route for told, route in ((file.exposure_time, Route.PHOTOGRAPH), (file.scanned, Route.SCAN)) if told is not None and camera), Route.PICTURE)
            across, raw = file.scanned or 0.0, Path(Path(held.file).stem).suffix.lower()
            notes = (across > 0.0, "resolution", f"{_LENGTH_UNITS['in'] * (file.density or 0.0):.0f} dpi spans {across:.3g} m"), (raw in RAW_HEIF_SUFFIXES, "developed from", raw)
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


def visit_frames[T](frames: Iterable[tuple[Frame, Path]], use: Callable[[int, ImageCodes], Outcome[T]], /) -> Outcome[tuple[T, ...]]:
    """Streams display-coded crops for `frames` one source at a time into `use`."""
    parts = (Crop(path=source, picture=frame.index, region=frame.source_bounds, size=frame.size, gain=frame.gain, gray=frame.gray) for frame, source in frames)
    return read_crops(parts, use, clip=_read_clip)


def read_frame(frame: Frame, source: Path, /) -> Outcome[ImageCodes]:
    """A clip uses the frame number in the original file."""
    return visit_frames(((frame, source),), lambda _, codes: Ok(codes)).map(lambda held: held[0])
