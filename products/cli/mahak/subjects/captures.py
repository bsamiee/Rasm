"""Pictures of one thing with their origin, the conditions of each view and what a camera or a scanner says of them."""

from collections.abc import Mapping
from enum import auto, StrEnum
import math
from pathlib import Path
from typing import Annotated, Final

from expression import Ok
import msgspec
import OpenImageIO

from rasm.mahak.rubric.attributes import Attribute
from rasm.mahak.rubric.media import Medium
from rasm.mahak.views.frames import Card, Frame
from rasm.mahak.views.lights import Light, Rig
from rasm.mahak.views.shots import Channel, Form, View
from rasm.rasters.files.formats import Format
from rasm.rasters.files.images import opened
from rasm.records.faults import Outcome
from rasm.records.fields import Finite, Name, NonNegative, Positive

# --- [VALUES] ---------------------------------------------------------------------------

CLIPS: Final = frozenset({".avi", ".m2ts", ".m4v", ".mkv", ".mov", ".mp4", ".mpeg", ".mpg", ".mts", ".mxf", ".ogv", ".webm", ".wmv"})
STILLS: Final = frozenset(suffix for row in Format.readable() for suffix in row.suffixes) - CLIPS

# --- [TYPES] ----------------------------------------------------------------------------

# --- [ORIGINS]


class Route(StrEnum):
    """How a thing reached its pictures, each way open to different losses."""

    PICTURE = auto()
    PHOTOGRAPH = auto()
    SCAN = auto()
    MAPS = auto()
    CPU = auto()
    GPU = auto()
    HOST = auto()
    EXCHANGE = auto()

    @property
    def recorded(self) -> bool:
        """Whether an instrument recorded a real thing, which has no revision and no renderer."""
        return self in {Route.PHOTOGRAPH, Route.SCAN}


class Scale(StrEnum):
    """How the physical width of a source is known."""

    STATED = auto()
    ESTIMATED = auto()
    ASSUMED = auto()


class Provenance(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """The origin of a source, with what identifies its producer, its specimen and its renderer."""

    route: Route
    producer: str = ""
    revision: str = ""
    specimen: str = ""
    input: str = ""
    renderer: str = ""
    output_transform: str = ""
    scale: Scale = Scale.STATED
    settings: Mapping[str, str] = {}

    @property
    def lacking(self) -> tuple[str, ...]:
        """What the ledger still needs to identify the source and its renderer."""
        stated = {
            "route": "" if self.route is Route.PICTURE else self.route,
            "producer": self.producer,
            "specimen": self.specimen,
            "input": self.input,
            "output transform": self.output_transform,
            **({} if self.route.recorded else {"revision": self.revision, "renderer": self.renderer}),
        }
        return tuple(name for name, text in stated.items() if not text.strip())

    @property
    def identified(self) -> bool:
        """Whether the ledger can identify the source and its renderer."""
        return not self.lacking


# --- [CAPTURES]


class Capture(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """A still, a clip or one numbered frame, and the conditions it was taken in.

    `width` is the meters its columns span, `distance` those from the camera to the thing and `thickness` those light
    crosses in it. `elevation` is the camera's height above the surface in degrees. `rig` states lamps that stand apart
    from those of `light`, `card` a patch of known reflectance, and `specimen` the thing where the views show several.
    """

    file: Name
    specimen: str = ""
    view: View | None = None
    light: Light | None = None
    rig: Rig | None = None
    channel: Channel | None = None
    setting: Annotated[str, msgspec.Meta(max_length=32, pattern=r"^[\w-]*$")] = ""
    place: int = 0
    index: int | None = None
    time: NonNegative | None = None
    rate: Positive | None = None
    form: Form | None = None
    width: Positive | None = None
    elevation: Annotated[float, msgspec.Meta(ge=-90, le=90)] | None = None
    distance: Positive | None = None
    thickness: Positive | None = None
    origin: tuple[Finite, Finite] | None = None
    card: Card | None = None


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


class Captures(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """The manifest a producer writes: one thing, its origin, every view of it and the manifest it stands beside, `medium` None where nobody stated one."""

    name: Name
    medium: Medium | None = None
    provenance: Provenance
    captures: Annotated[tuple[Capture, ...], msgspec.Meta(min_length=1)]
    families: frozenset[str] = frozenset()
    reference: Name | None = None
    anchor: Anchor | None = None


class Evidence(msgspec.Struct, frozen=True, kw_only=True):
    """The native pictures acquired from one source, with what acquiring them found."""

    frames: tuple[tuple[Frame, Path], ...]
    identity: str
    provenance: Provenance
    captures: tuple[Capture, ...] = ()
    faults: tuple[str, ...] = ()
    omitted: tuple[str, ...] = ()
    motion: Mapping[str, float] = {}


# --- [OPERATIONS] -----------------------------------------------------------------------


def described(file: Path, /) -> Outcome[tuple[Capture, Provenance]]:
    """Reads what a picture's own metadata settles: the instrument, its lens and exposure, and the width it spans.

    A camera names an exposure, and its focus distance and lens give an estimate of the width. A scanner names a
    resolution and no exposure, which gives the width itself. Any other file is a picture of unknown origin.

    Returns:
        The capture and its origin, or the fault of a file that holds no picture.
    """

    def read(image: OpenImageIO.ImageInput, /) -> Outcome[tuple[Capture, Provenance]]:
        spec = image.spec()
        text, number = spec.get_string_attribute, spec.get_float_attribute
        upright = spec.get_int_attribute("Orientation", 1) < 5
        columns, rows = (spec.width, spec.height) if upright else (spec.height, spec.width)
        make, model = text("Make").strip(), text("Model").strip()
        instrument = model if model.casefold().startswith(make.casefold()) else f"{make} {model}".strip()
        seconds, focal, equivalent, focus = (number(name) for name in ("ExposureTime", "Exif:FocalLength", "Exif:FocalLengthIn35mmFilm", "Exif:SubjectDistance"))
        distance = focus if focal / 1000.0 < focus < 1000.0 else None
        resolution = number("XResolution" if upright else "YResolution") * (100.0 if text("ResolutionUnit") == "cm" else 1.0 / 0.0254)
        readings = {
            "lens": text("Exif:LensModel"),
            "focal length": f"{focal:g} mm" if focal > 0.0 else "",
            "shutter": f"{seconds:g} s" if seconds > 0.0 else "",
            "aperture": f"f/{number('FNumber'):g}" if number("FNumber") > 0.0 else "",
            "sensitivity": f"ISO {number('Exif:PhotographicSensitivity'):g}" if number("Exif:PhotographicSensitivity") > 0.0 else "",
            "taken": text("Exif:DateTimeOriginal"),
        }
        stated = Provenance(
            route=Route.PICTURE,
            producer=instrument,
            input=file.name,
            output_transform="sRGB" if number("Exif:ColorSpace") == 1.0 else text("ICCProfile:profile_description"),
            settings={name: reading for name, reading in readings.items() if reading},
        )
        match instrument, seconds > 0.0:
            case "", _:
                return Ok((Capture(file=str(file)), msgspec.structs.replace(stated, settings={})))
            case _, True:
                width = math.hypot(36.0, 24.0) * (distance - focal / 1000.0) / equivalent * columns / math.hypot(columns, rows) if distance is not None and equivalent > 0.0 else None
                origin = msgspec.structs.replace(stated, route=Route.PHOTOGRAPH, scale=Scale.STATED if width is None else Scale.ESTIMATED)
                return Ok((Capture(file=str(file), distance=distance, width=width), origin))
            case _:
                width = columns / resolution if resolution > 0.0 else None
                return Ok((Capture(file=str(file), width=width), stated if width is None else msgspec.structs.replace(stated, route=Route.SCAN)))

    return opened(file, read)
