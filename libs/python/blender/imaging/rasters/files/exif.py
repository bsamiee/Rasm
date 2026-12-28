"""Statements of photographs about themselves: the camera, its lens and exposure, where and when it stood, and the scale of the picture."""

from collections.abc import Mapping
from datetime import datetime
from functools import partial
import math
import pathlib
from typing import Self

from expression.collections import Block
from expression.extra.result import catch
import msgspec

from rasm.rasters.files.images import DisplayPart, LIGHT, opened, unbroken
from rasm.records.faults import Outcome

# --- [TYPES] ----------------------------------------------------------------------------


class Camera(msgspec.Struct, frozen=True, kw_only=True):
    """Maker and model of a device, each empty where nobody states it."""

    make: str = ""
    model: str = ""

    @property
    def name(self) -> str:
        """Both as people say them, the maker once where the model opens with its first word."""
        opening = tuple(text.casefold().split()[:1] for text in (self.make, self.model))
        return self.model if opening[0] == opening[1] else f"{self.make} {self.model}".strip()


class Photograph(msgspec.Struct, frozen=True, kw_only=True):
    """Camera, lens, exposure, standpoint and scale of a still, empty or `None` where its header leaves one out.

    `size` is upright columns and rows, and `density` counts pixels a meter along the columns. Lengths
    are meters, `equivalent_focal_length` that of a 36 by 24 mm frame with the same view. `focus` is
    `None` also past 1000 m, which cameras write for infinity. `bias` is the exposure in stops the
    photographer asked for beside the metered one, `bracketed` where the camera stepped it by itself.
    `taken` is the camera's own clock as EXIF writes it and `moment` the same instant wherever the clock stood, for a header
    that knows its time zone or has a satellite's time. `place` is latitude and longitude in radians, north and east
    positive, with the meters above the sea, and `heading` the way the camera looked, in radians from true north
    toward east. `profile` names the color encoding by its ICC profile, H.273
    codes, interop ID or chromaticities, and `linear` tells that the numbers are light, as floating point files hold.
    """

    size: tuple[int, int]
    camera: Camera
    software: str
    lens: str
    taken: str
    moment: datetime | None
    place: tuple[float, float, float] | None
    heading: float | None
    profile: str
    linear: bool
    focal_length: float | None
    equivalent_focal_length: float | None
    focus: float | None
    exposure_time: float | None
    f_number: float | None
    sensitivity: float | None
    bias: float | None
    bracketed: bool
    density: float | None

    @classmethod
    def read(cls, path: pathlib.Path, /) -> Outcome[Self]:
        """Reads the header of any still `read_display` shows.

        Returns:
            Photograph, or the fault of a file that shows no picture or ends before it does.
        """
        return opened(path, lambda image: unbroken(path, image).bind(partial(DisplayPart.of, path))).map(cls._stated)

    @classmethod
    def _stated(cls, part: DisplayPart, /) -> Self:
        spec = part.spec

        def text(name: str, /) -> str:
            return spec.get_string_attribute(name).strip()

        def amount(name: str, /) -> float | None:
            return spec.get_float_attribute(name) or None

        def meters(name: str, /) -> float | None:
            return None if (length := amount(name)) is None else length / 1000.0

        def angle(name: str, behind: str, /) -> float:
            """Radians of a coordinate written in degrees, minutes and seconds, `nan` where the header has none."""
            match spec.getattribute(f"GPS:{name}"):
                case (degrees, minutes, seconds):
                    return math.radians(degrees + minutes / 60.0 + seconds / 3600.0) * (-1.0 if text(f"GPS:{name}Ref") == behind else 1.0)
                case _:
                    return math.nan

        def clocks() -> tuple[str, ...]:
            """Times with their distance from UTC, the camera's own before that of a satellite."""
            match spec.getattribute("GPS:TimeStamp"):
                case (hours, minutes, seconds):
                    satellite = (f"{text('GPS:DateStamp')} {hours // 1:02.0f}:{minutes // 1:02.0f}:{seconds // 1:02.0f}+00:00",)
                case _:
                    satellite = ()
            return (f"{text('Exif:DateTimeOriginal')}{text('Exif:OffsetTimeOriginal')}", *satellite)

        focal_length, focus, resolution = meters("Exif:FocalLength"), amount("Exif:SubjectDistance"), amount("YResolution" if part.turned else "XResolution")
        rated = ("PhotographicSensitivity", "RecommendedExposureIndex", "StandardOutputSensitivity", "ISOSpeed")
        units = {**dict.fromkeys(("in", "inch", 2), 1.0 / 0.0254), **dict.fromkeys(("cm", 3), 100.0)}
        unit = units.get(spec.getattribute("ResolutionUnit"))
        bias, codes, corners = (spec.getattribute(name) for name in ("Exif:ExposureBiasValue", "CICP", "chromaticities"))
        encodings = (
            text("ICCProfile:profile_description"),
            "color tags {}-{}-{}".format(*codes) if isinstance(codes, tuple) else "",
            text("colorInteropID"),
            f"chromaticities {', '.join(f'{corner:.4g}' for corner in corners)}" if isinstance(corners, tuple) else "",
            "sRGB" if spec.get_int_attribute("Exif:ColorSpace") == 1 else "",
        )
        latitude, longitude, heading = angle("Latitude", "S"), angle("Longitude", "W"), spec.getattribute("GPS:ImgDirection")
        height = spec.get_float_attribute("GPS:Altitude") * (-1.0 if spec.get_int_attribute("GPS:AltitudeRef") else 1.0)
        return cls(
            size=part.size,
            camera=Camera(make=text("Make"), model=text("Model")),
            software=text("Software"),
            lens=text("Exif:LensModel"),
            taken=text("Exif:DateTimeOriginal"),
            moment=Block(clocks()).choose(lambda clock: _instant(clock).to_option()).try_head().to_optional(),
            place=(latitude, longitude, height) if math.isfinite(latitude + longitude + height) else None,
            heading=math.remainder(math.radians(heading), math.tau) if isinstance(heading, float) and text("GPS:ImgDirectionRef") == "T" else None,
            profile=next(filter(None, encodings), ""),
            linear=spec.channelformat(0).basetype in LIGHT,
            focal_length=focal_length,
            equivalent_focal_length=meters("Exif:FocalLengthIn35mmFilm"),
            focus=focus if focus is not None and (focal_length or 0.0) < focus < 1000.0 else None,
            exposure_time=amount("ExposureTime"),
            f_number=amount("FNumber"),
            sensitivity=next((found for name in rated if (found := amount(f"Exif:{name}")) is not None and found != 65535.0), None),
            bias=float(bias) if isinstance(bias, int | float) else None,
            bracketed=spec.get_int_attribute("Exif:ExposureMode") == 2,
            density=None if resolution is None or unit is None else resolution * unit,
        )

    @property
    def scanned(self) -> float | None:
        """Meters the columns span at the density a scanner writes, `None` for a picture a camera exposed or one no finer than a screen, as programs write that density into any file."""
        return None if self.density is None or self.density <= 96.0 / 0.0254 or self.exposure_time is not None else self.size[0] / self.density

    @property
    def settings(self) -> Mapping[str, str]:
        """What it states of its lens, time and exposure as people write them, a value it leaves out being absent."""
        numbers = (("focal length", "{:g} mm", None if self.focal_length is None else 1000.0 * self.focal_length), ("shutter", "{:g} s", self.exposure_time))
        amounts = (*numbers, ("aperture", "f/{:g}", self.f_number), ("sensitivity", "ISO {:g}", self.sensitivity))
        words = {"lens": self.lens, "taken": self.taken, **{name: form.format(amount) for name, form, amount in amounts if amount is not None}}
        return {name: text for name, text in words.items() if text}

    @property
    def width(self) -> float | None:
        """Meters the columns span at the focus distance, for a picture nobody cropped, `None` where its lens or focus is unknown."""
        match self.focus, self.focal_length, self.equivalent_focal_length:
            case float(focus), float(focal_length), float(equivalent):
                return math.hypot(0.036, 0.024) * (focus - focal_length) / equivalent * self.size[0] / math.hypot(*self.size)
            case _:
                return None


# --- [OPERATIONS] -----------------------------------------------------------------------


@catch(exception=ValueError)
def _instant(clock: str, /) -> datetime:
    return datetime.strptime(clock, "%Y:%m:%d %H:%M:%S%z")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Camera", "Photograph"]
