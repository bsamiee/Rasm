"""Pictures of one thing with their origin, the conditions of each and what a person, a camera, a scanner or a ruler in the picture says of its width."""

from collections import Counter
from collections.abc import Mapping
import copy
from functools import cache
from itertools import batched, chain, groupby
import math
from pathlib import Path
from typing import Annotated, Final, override

from cyclopts.types import PositiveFloat
from expression import Ok
import msgspec

from rasm.mahak.rubric.attributes import Attribute
from rasm.mahak.rubric.media import Medium
from rasm.mahak.views.frames import Card, Frame, requested, Side
from rasm.mahak.views.shots import Conditions, Scale
from rasm.rasters.files.clips import Clip
from rasm.rasters.files.exif import Photograph
from rasm.rasters.files.formats import Format
from rasm.rasters.files.photos import develop, SUFFIXES
from rasm.records.faults import Outcome
from rasm.records.fields import Finite, Name, NonNegative, Positive
from rasm.records.hashes import content_hash, file_hash
from rasm.records.iterables import grouped
from rasm.records.structs import FieldEnum

# --- [VALUES] ---------------------------------------------------------------------------

INCH: Final = 0.0254
STILLS: Final = frozenset(suffix for row in Format.readable() for suffix in row.suffixes) - Clip.suffixes - SUFFIXES

# --- [TYPES] ----------------------------------------------------------------------------

# --- [ORIGINS]


class Route(FieldEnum):
    """How a thing reached its pictures, each way open to different losses, with what of its origin the ledger needs stated. Its file is all the revision a render or a downloaded map set has, and Mahak renders the maps."""

    PICTURE = "picture", ()
    PHOTOGRAPH = "photograph", ("producer", "output_transform")
    SCAN = "scan", ("producer", "output_transform")
    MAPS = "maps", ("producer",)
    RENDER = "render", ("renderer", "output_transform")
    CPU = "cpu", ("producer", "revision", "renderer", "output_transform")
    GPU = "gpu", ("producer", "revision", "renderer", "output_transform")
    EXCHANGE = "exchange", ("producer", "revision", "renderer", "output_transform")

    needs: tuple[str, ...]

    @property
    def recorded(self) -> bool:
        """Whether an instrument recorded a real thing."""
        return self in {Route.PHOTOGRAPH, Route.SCAN}


class Provenance(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """The origin of a source, with what identifies its producer, its specimen and its renderer."""

    route: Route = Route.PICTURE
    producer: str = ""
    revision: str = ""
    specimen: str = ""
    input: str = ""
    renderer: str = ""
    output_transform: str = ""
    settings: Mapping[str, str] = {}

    @property
    def lacking(self) -> tuple[str, ...]:
        """What the ledger still needs to identify the source, before all else what it is."""
        unsaid = tuple(f"`{name}`" for name in self.route.needs if not getattr(self, name).strip())
        return ("origin, as `#photograph`, `#scan` or `#render` behind its name says it",) if self.route is Route.PICTURE else unsaid

    def filled(self, *found: "Provenance") -> "Provenance":
        """Fills what it leaves out from what the files themselves say, as far as every one of them says it."""
        routes, first = {origin.route for origin in found}, next(iter(found), Provenance())
        told = {name: tuple(getattr(origin, name) for origin in found) for name in ("producer", "renderer", "output_transform") if not getattr(self, name)}
        settings = {name: text for name, text in first.settings.items() if all(origin.settings.get(name) == text for origin in found)}
        return copy.replace(
            self,
            route=first.route if self.route is Route.PICTURE and len(routes) == 1 else self.route,
            settings={**settings, **self.settings},
            **{name: ", ".join(dict.fromkeys(texts)) for name, texts in told.items() if all(texts)},
        )


# --- [CAPTURES]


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


class Anchor(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """A real original, untouched or with one thing taken away by a measured amount, which shows whether a judge sees the loss.

    `original` names the picture every step was made from, `loss` what was taken away, `amount` how much in its own
    unit, `difference` how far the step stands from the original in just noticeable differences, and `attributes` what the loss lowers.
    """

    original: Name
    loss: Name
    amount: str = ""
    difference: NonNegative = 0.0
    attributes: Annotated[frozenset[Attribute], msgspec.Meta(min_length=1)]


class Captures(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """The manifest of one thing: its origin, every view of it and what it stands beside.

    Whatever it leaves out comes from the pictures themselves. A capture can name them by a pattern, `*.jpg`, for all
    that no other capture names, and a manifest without captures takes every picture beside it. `omitted` says which
    of those it was read without, and why.
    """

    name: str = ""
    medium: Medium | None = None
    provenance: Provenance = Provenance()
    captures: tuple[Capture, ...] = ()
    families: frozenset[str] = frozenset()
    reference: str = ""
    anchor: Anchor | None = None
    omitted: tuple[str, ...] = ()

    @property
    def description(self) -> str:
        """The pictures it holds, the meters they span with how far a width nobody states can be trusted, and the views they show."""
        settings, first, count, moving = self.provenance.settings, Path(self.captures[0].file), len(self.captures), len({capture.file for capture in self.captures if capture.index is not None})
        unknown = " ".join(("of unknown width", *(f"({settings[name]} if a scanner wrote it)" for name in ("resolution",) if name in settings)))
        scaled = self.medium is None or self.medium.scaled
        known = {Scale.STATED: "", Scale.ESTIMATED: "estimated from the focus distance", Scale.ASSUMED: "assumed"}
        kind = "clip" if self.provenance.route is Route.PICTURE and first.suffix.lower() in Clip.suffixes else self.provenance.route
        widths = sorted(capture.width for capture in self.captures if capture.width is not None)
        grounds = Counter(filter(None, (known[capture.scale] if capture.width is not None else unknown if scaled else "" for capture in self.captures)))
        return ", ".join((
            f"clip of {moving} pictures from {first.name}" if moving else f"{kind} {first.name}{f' and {count - 1} more' if count > 1 else ''}",
            *(f"{' to '.join(dict.fromkeys(f'{width:.3g}' for width in (widths[0], widths[-1])))} m across" for _ in widths[:1]),
            *(ground if held == count else f"{held} {ground}" for ground, held in grounds.items()),
            *(f"showing {', '.join(views)}" for views in (dict.fromkeys("/".join(capture.names) for capture in self.captures if capture.view is not None),) if views),
            *filter(None, (settings.get("exposures"),)),
        ))


class Reading(msgspec.Struct, frozen=True, kw_only=True):
    """What a file says of itself: a capture with the width it settles, the origin of its picture and the stops a camera set it apart by in a row of exposures."""

    capture: Capture
    origin: Provenance = Provenance()
    bracket: float | None = None


class Evidence(msgspec.Struct, frozen=True, kw_only=True):
    """The native pictures acquired from one source, with what acquiring them found."""

    frames: tuple[tuple[Frame, Path], ...]
    identity: str
    provenance: Provenance
    faults: tuple[str, ...] = ()
    omitted: tuple[str, ...] = ()
    motion: Mapping[str, float] = {}

    @property
    def rasters(self) -> Mapping[str, str]:
        """The file behind each source."""
        return {frame.source: str(path) for frame, path in self.frames}

    @classmethod
    def joined(cls, parts: "tuple[Evidence, ...]", /) -> "Evidence":
        """Brings together what was acquired of several pieces, under the origin of the first."""
        motion = grouped(chain.from_iterable(part.motion.items() for part in parts))
        return cls(
            frames=tuple(chain.from_iterable(part.frames for part in parts)),
            identity=parts[0].identity if len(parts) == 1 else content_hash(cls, *(part.identity for part in parts)).hex(),
            provenance=parts[0].provenance,
            faults=tuple(dict.fromkeys(chain.from_iterable(part.faults for part in parts))),
            omitted=tuple(chain.from_iterable(part.omitted for part in parts)),
            motion={name: max(shares) for name, shares in motion.items()},
        )


class ListedShot(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """One picture a producer is to take: the entry its manifest takes, the columns and rows to take it at and the seconds a clip lasts."""

    capture: Capture
    pixels: tuple[int, int]
    seconds: float | None = None

    @override
    def __str__(self) -> str:
        columns, rows = self.pixels
        return f"{self.capture.file}: {', '.join((f'{columns} by {rows} px', *self.capture.amounts, *(f'{seconds:g} s long' for seconds in (self.seconds,) if seconds is not None)))}"


# --- [OPERATIONS] -----------------------------------------------------------------------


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


@cache
def clip_of(path: Path, /) -> Outcome[Clip]:
    """Reads the size, times, hashes and camera of a clip once a run."""
    return Clip.read(path)


def described(capture: Capture, cache: Path, route: Route = Route.PICTURE, /) -> Outcome[Reading]:
    """Completes a capture by what its file says: the instrument, its lens and exposure, and the width it spans.

    A width comes from the first of these that has one: a ruler of the capture, the capture itself, the resolution of a
    scanner, and the lens and focus distance of a camera, which only estimate it. A `route` tells what the picture is.
    Without one, a camera names an exposure, and a scanner itself and a resolution finer than a screen's, which programs
    write into any file. Camera raw and HEIC are developed into `cache` once, and the capture names the file they became.

    Returns:
        The reading, or the fault of a file that holds no picture.
    """
    file = Path(capture.file)

    def settled(columns: int, scanned: float | None = None, estimated: float | None = None, /) -> Capture:
        ruled = None if capture.ruler is None else capture.ruler.width(columns)
        known = ((ruled, Scale.STATED), (capture.width, capture.scale), (scanned, Scale.STATED), (estimated, Scale.ESTIMATED))
        span, scale = next(((meters, scale) for meters, scale in known if meters is not None), (None, Scale.STATED))
        return copy.replace(capture, width=span, scale=scale)

    def moving(clip: Clip, /) -> Reading:
        camera, (primaries, transfer, matrix, _) = clip.camera.name, clip.cicp
        tags = "untagged, shown as sRGB" if {primaries, transfer} == {2} else f"color tags {primaries}-{transfer}-{matrix}"
        return Reading(capture=settled(clip.size[0]), origin=Provenance(route=Route.PHOTOGRAPH if camera else Route.PICTURE, producer=camera, output_transform=tags))

    def still(photo: Photograph, /) -> Reading:
        camera, scanned = photo.camera.name, photo.scanned
        told = Route.PICTURE if not camera else Route.PHOTOGRAPH if photo.exposure_time is not None else Route.PICTURE if scanned is None else Route.SCAN
        origin = told if route is Route.PICTURE else route
        held = settled(photo.size[0], scanned if origin is Route.SCAN else None, photo.width if told is Route.PHOTOGRAPH else None)
        settings = {**photo.settings, **({} if scanned is None else {"resolution": f"{INCH * (photo.density or 0.0):.0f} dpi spans {scanned:.3g} m"})}
        tags = photo.profile or "untagged, shown as sRGB"
        return Reading(
            capture=copy.replace(held, distance=held.distance or photo.focus),
            origin=Provenance(route=origin, producer=camera or photo.software, renderer=photo.software, output_transform=tags, settings=settings),
            bracket=photo.bias if photo.bracketed else None,
        )

    def developed(digest: bytes, /) -> Outcome[Reading]:
        target = cache / "photos" / digest.hex() / f"{file.name}.tif"
        ready = Ok(target) if target.is_file() else develop(file, target)
        return ready.bind(lambda held: described(copy.replace(capture, file=str(held)), cache, route)).map(
            lambda reading: copy.replace(reading, origin=copy.replace(reading.origin, settings={**reading.origin.settings, "developed from": file.suffix.lower()}))
        )

    match file.suffix.lower():
        case suffix if suffix in Clip.suffixes:
            return clip_of(file).map(moving)
        case suffix if suffix in SUFFIXES:
            return file_hash(file).bind(developed)
        case _:
            return Photograph.read(file).map(still)


def metered(readings: tuple[Reading, ...], /) -> tuple[tuple[Reading, ...], tuple[Reading, ...]]:
    """Parts the metered picture of each row of exposures a camera took of one thing, and every other picture, from the exposures beside it."""
    rows = groupby(readings, key=lambda reading: (reading.bracket is not None, copy.replace(reading.capture, file="")))
    alike = tuple((bracketed, tuple(group)) for (bracketed, _), group in rows)
    taken = tuple(row for bracketed, group in alike for row in batched(group, len({reading.bracket for reading in group}) if bracketed else 1, strict=False))
    middle = tuple(sorted(row, key=lambda reading: reading.bracket or 0.0)[len(row) // 2] for row in taken)
    return middle, tuple(reading for row, first in zip(taken, middle, strict=True) for reading in row if reading is not first)
