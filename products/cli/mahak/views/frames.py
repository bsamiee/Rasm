"""Capture conditions and fully resolved image frames."""

from collections.abc import Iterable, Iterator
import copy
from enum import auto, StrEnum
from itertools import product
import math
from pathlib import Path
import sys
from typing import Annotated, Final, Self

from expression import Ok
import msgspec

from rasm.lighting_design.rigs.emitters import Angle
from rasm.lighting_design.rigs.placement import Rig
from rasm.lighting_design.rigs.skies import PhotographedSky
from rasm.mahak.rubric.attributes import Attribute
from rasm.mahak.views.lights import cache_sky, Light, resolve_sky, Standpoint, SunAngles
from rasm.mahak.views.shots import Channel, CROP_SIZE, Form, SCALE_SPAN, Shot, STILL_SIZE, View, WHOLE_SIZE
from rasm.records.faults import Outcome
from rasm.records.fields import Finite, NonNegative, Positive
from rasm.records.structs import layered

# --- [VALUES] ---------------------------------------------------------------------------

_UNNAMED_SHOT: Final = Shot(width=math.inf, elevation=None, form=None, lights=tuple(Light), rate=1.0)
_HORIZON_RATIO: Final = 4.0

# --- [TYPES] ----------------------------------------------------------------------------


class Side(StrEnum):
    """Comparison role of a frame."""

    CANDIDATE = auto()
    REFERENCE = auto()


class Factor(StrEnum):
    """Capture condition key matching its wire field name."""

    WIDTH = auto()
    FORM = auto()
    EXPOSURE = "white"
    LIGHT = auto()
    LAMPS = "rig"
    ELEVATION = auto()
    DISTANCE = auto()
    THICKNESS = auto()
    BACKDROP = auto()
    CADENCE = "rate"
    SPEED = "slowdown"


class Ruler(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Physical distance in meters between two pixel endpoints from the top-left corner."""

    ends: tuple[tuple[Finite, Finite], tuple[Finite, Finite]]
    meters: Positive

    def __post_init__(self) -> None:
        """Refuses a zero-length ruler."""
        if self.ends[0] == self.ends[1]:
            raise ValueError("both ends of a ruler lie on one pixel")


class _FrameBase(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    specimen: str = ""
    view: View | None = None
    light: str = ""
    channel: Channel | None = None
    setting: Annotated[str, msgspec.Meta(max_length=64, pattern=r"^[\w.-]*$")] = ""
    distance: Positive | None = None
    thickness: Positive | None = None
    backdrop: Positive | None = None
    origin: tuple[Finite, Finite] | None = None
    estimated: frozenset[Factor] = frozenset()

    @property
    def names(self) -> tuple[str, ...]:
        """Non-empty view, light, channel, and setting tokens."""
        return tuple(filter(None, (self.view, self.light, self.channel, self.setting)))

    @property
    def shot(self) -> Shot:
        """Shot specification from channel or view, or an unconstrained default."""
        match self.channel, self.view:
            case Channel(), _:
                return View.MAPS.shot
            case None, View(shot=shot):
                return shot
            case _:
                return _UNNAMED_SHOT


class Conditions(_FrameBase, frozen=True, kw_only=True, omit_defaults=True):
    """Stated physical, lighting, camera, and timing metadata for a capture."""

    rig: Rig | None = None
    sun: SunAngles | None = None
    standpoint: Standpoint | None = None
    slope: Annotated[float, msgspec.Meta(ge=0.0, le=180.0)] | None = None
    form: Form | None = None
    width: Positive | Ruler | None = None
    elevation: Annotated[float, msgspec.Meta(ge=-90.0, le=90.0)] | None = None
    white: tuple[Positive, Positive, Positive] | None = None
    index: Annotated[int, msgspec.Meta(ge=0)] | None = None
    time: NonNegative | None = None
    rate: Positive | None = None
    slowdown: Positive | None = None

    @property
    def lighting(self) -> Rig:
        """Explicit rig, or preset rig for `light` (defaulting to overcast)."""
        return self.rig or Light(self.light or Light.OVERCAST).rig

    @property
    def missing_factors(self) -> frozenset[Factor]:
        """Factors left unstated by this record."""
        return frozenset(factor for factor in Factor if getattr(self, factor) in {None, ""})

    def with_defaults(self, fallback: _FrameBase, /) -> Self:
        """Fills omitted fields from `fallback`, preserving uncertainty flags."""
        return msgspec.structs.replace(layered(self, fallback), estimated=self.estimated | fallback.estimated & self.missing_factors)

    def width_for(self, columns: int, /) -> float | None:
        """Physical width in meters across `columns` pixels."""
        return columns * self.width.meters / math.dist(*self.width.ends) if isinstance(self.width, Ruler) else self.width

    def resolve_lighting(self, folder: Path, cache: Path, /) -> Outcome[Self]:
        """Resolves solar angles, geographic standpoint, or a photographed sky into `rig`."""

        def under(light: str, rig: Rig, /, *, estimated: bool = False) -> Self:
            return msgspec.structs.replace(self, light=light, rig=rig, estimated=self.estimated | ({Factor.LAMPS} if estimated else set()))

        match self:
            case Conditions(rig=Rig(sky=PhotographedSky(file=file) as shown) as rig) if (folder / file).is_file():
                return cache_sky(folder / file, cache).map(lambda name: under(self.light, msgspec.structs.replace(rig, sky=msgspec.structs.replace(shown, file=name))))
            case Conditions(rig=None, sun=SunAngles(rig=rig)):
                return Ok(under(self.light or Light.SUN, rig))
            case Conditions(rig=None, light=Light.SUN, standpoint=Standpoint(estimated=guess, rig=day)) | Conditions(rig=None, light="", standpoint=Standpoint(estimated=False as guess, rig=day)):
                return day.map(lambda rig: under(Light.SUN, rig, estimated=guess))
            case Conditions(rig=None, light=name) if name and name not in Light:
                return resolve_sky(name, folder, cache).map(lambda held: under(held[0], held[1], estimated=held[2]))
            case _:
                return Ok(self)


class Frame(_FrameBase, frozen=True, kw_only=True, omit_defaults=True):
    """Resolved image frame at display resolution, with source crop bounds, gain, and uncertainty sets."""

    side: Side
    source: str = ""
    content: str = ""
    place: int = 0
    crop: int = 0
    rig: Rig = Light.OVERCAST.rig
    slope: float | None = None
    form: Form = Form.PANEL
    width: float = 1.0
    elevation: float = 90.0
    white: tuple[float, float, float] = (1.0, 1.0, 1.0)
    index: int = 0
    time: float = 0.0
    rate: float = 0.0
    slowdown: float = 1.0
    unknown: frozenset[Factor] = frozenset()
    gain: float = 1.0
    gray: tuple[float, float, float] | None = None
    columns: int
    rows: int
    sampled: int = sys.maxsize
    bounds: tuple[float, float, float, float] | None = None

    @classmethod
    def from_conditions(cls, side: Side, stated: Conditions, size: tuple[int, int], /, *, place: int = 0) -> "Frame":
        """Resolves a frame of `(columns, rows)` from stated conditions and view defaults."""
        held = stated.with_defaults(Conditions(form=stated.shot.form, elevation=stated.shot.elevation, slowdown=1.0))
        cadence, moving = held.rate or 1.0, (held.index, held.time) != (None, None)
        moment = {"index": round((held.time or 0.0) * cadence), "time": (held.index or 0) / cadence}
        unknown = held.missing_factors
        usual = {"side": side, "place": place, "columns": size[0], "rows": size[1], "unknown": unknown, **moment}
        known = {name: value for name in cls.__struct_fields__ if (value := getattr(held, name, None)) is not None}
        settled = {"rate": cadence * moving, "width": held.width_for(size[0]) or 1.0, "estimated": held.estimated - unknown}
        begun = msgspec.convert({**usual, **known, **settled}, cls)
        return begun if stated.rig is not None else begun.with_rig(held.lighting)

    def with_rig(self, rig: Rig, /) -> "Frame":
        """Applies `rig`, mirroring the primary lamp into the camera when the view requests it."""
        return copy.replace(self, rig=rig.mirrored(Angle(elevation=math.radians(self.elevation))) if self.shot.mirrored else rig)

    def masked_by(self, other: "Frame", /) -> "Frame":
        """Restricts caption certainty to factors known on both sides of a pair."""
        return copy.replace(self, unknown=self.unknown | other.unknown, estimated=self.estimated | other.estimated)

    @property
    def size(self) -> tuple[int, int]:
        """Dimensions `(columns, rows)` in pixels."""
        return self.columns, self.rows

    @property
    def is_clip(self) -> bool:
        """Whether this frame belongs to a motion clip."""
        return self.rate > 0.0

    @property
    def is_whole_still(self) -> bool:
        """Whether this frame is an uncropped, lit still image."""
        return self.channel is None and not (self.crop or self.is_clip)

    @property
    def identity(self) -> tuple[object, ...]:
        """Pixel-determining cache key."""
        return self.content, self.bounds, *self.size, self.gain, self.gray

    @property
    def source_key(self) -> tuple[object, ...]:
        """Key identifying the uncut still or clip on its side."""
        return self.view, self.light, self.channel, self.setting, self.place, self.is_clip

    @property
    def track_key(self) -> tuple[object, ...]:
        """Key identifying a still, crop, or clip track on its side."""
        return *self.source_key, self.crop

    @property
    def match_label(self) -> str:
        """Side-independent label shared by matched frames."""
        numbered = (f"crop{self.crop}", self.crop), (f"place{self.place}", self.place), (f"{self.time:.6f}s", self.is_clip)
        return "-".join((*self.names, *(name for name, counts in numbered if counts)))

    @property
    def file(self) -> str:
        """Unique image filename within its comparison."""
        return f"{'-'.join(filter(None, (self.side, self.match_label)))}.png"

    @property
    def uncertain_factors(self) -> frozenset[Factor]:
        """Factors holding default or estimated values."""
        return self.unknown | self.estimated

    @property
    def description(self) -> str:
        """Blind caption listing known dimensions and conditions without disclosing producer or sky filename."""
        light = self.light if self.light in {"", *Light} else "photographed sky"
        named = (self.view or "", None), (light, Factor.LIGHT), (self.form, Factor.FORM), (self.channel or "", None), (self.setting, None)
        still = (f"{self.width:.3g} m across", Factor.WIDTH), (f"{self.elevation:.3g}° elevation", Factor.ELEVATION), (f"{self.thickness or 0.0:.3g} m thick", Factor.THICKNESS)
        slowed = "" if self.slowdown == 1.0 else f"{self.slowdown:.3g} times slower than life"
        clip = ((f"{self.time:g} s", Factor.CADENCE), (f"{self.rate:g} fps", Factor.CADENCE), (slowed, Factor.SPEED), (f"frame {self.index}", None)) if self.is_clip else ()
        shown = ("in black and white" if self.gray else "", None), (f"crop {self.crop}" if self.crop else "", None)
        known = (text for text, factor in (*named, *still, *clip, *shown) if text and factor not in self.uncertain_factors)
        return ", ".join((f"{self.columns} by {self.rows} px", *known))

    @property
    def attributes(self) -> frozenset[Attribute]:
        """Rubric attributes visible at this frame's geometry, scale, cadence, and color."""
        shot, named, finest = self.shot, self.channel or self.view, self.width * min(1.0, CROP_SIZE / self.columns)
        own = frozenset(Attribute if named is None else named.attributes)
        flat = shot.is_overhead and self.elevation >= 75.0 and self.form is Form.PANEL and not self.is_clip and Factor.WIDTH not in self.unknown
        widest = math.inf if named is None and self.origin is not None and not self.crop else SCALE_SPAN * self.width
        near = (view.attributes for view in View if view.shot.is_overhead and not view.shot.rate and finest / SCALE_SPAN <= view.shot.width <= widest)
        shown = frozenset(own if shot.sheet_repeats else ()).union(*near) if flat else own
        lost = (Attribute.MOTION, shot.rate > 0.0 and not self.is_clip), (Attribute.COLOR, self.gray is not None)
        return shown.difference(attribute for attribute, gone in lost if gone)

    def differences(self, other: "Frame", /) -> tuple[str, ...]:
        """Factor names where both frames state conflicting values."""

        def near(share: float, /, *numbers: tuple[float | None, float | None]) -> bool:
            return all(math.isclose(one or 0.0, two or 0.0, rel_tol=share) for one, two in numbers)

        slower, faster = sorted((self.rate, other.rate))
        agreed = {
            Factor.WIDTH: (self.pitch, other.pitch) != (None, None) or near(0.02, *zip(self.extent, other.extent, strict=True)),
            Factor.FORM: self.form is other.form,
            Factor.EXPOSURE: near(0.07, *zip(self.white, other.white, strict=True)),
            Factor.LAMPS: self.rig.same_angles(other.rig) and math.isclose(self.slope or 0.0, other.slope or 0.0, abs_tol=5.0),
            Factor.ELEVATION: math.isclose(self.elevation, other.elevation, abs_tol=2.0),
            Factor.DISTANCE: near(0.25, (self.distance, other.distance)),
            Factor.THICKNESS: near(0.05, (self.thickness, other.thickness)),
            Factor.BACKDROP: near(0.05, (self.backdrop, other.backdrop)),
            Factor.CADENCE: not slower or abs(math.remainder(faster, slower)) <= 0.02 * faster,
            Factor.SPEED: near(0.05, (self.slowdown, other.slowdown)),
        }
        unstated = (self.unknown | other.unknown) - {Factor.BACKDROP}
        return tuple(factor.name.lower() for factor, agrees in agreed.items() if not agrees and factor not in unstated)

    @property
    def extent(self) -> tuple[float, float]:
        """Physical width and height in meters."""
        return self.width, self.width * self.rows / self.columns

    @property
    def is_oblique(self) -> bool:
        """Whether the camera views a flat panel at an oblique elevation below 90 degrees."""
        return self.form is Form.PANEL and self.elevation < 90.0

    @property
    def horizon_offset(self) -> float:
        """Meters above frame center where an oblique perspective view reaches the horizon cutoff."""
        return math.inf if self.distance is None or not self.is_oblique else self.distance * math.tan(math.radians(self.elevation)) * (1.0 - 1.0 / _HORIZON_RATIO)

    @property
    def footprint(self) -> tuple[float, float, float, float]:
        """Surface distances `(left, far, right, near)` in meters visible around frame center."""
        across, down = (0.5 * length for length in self.extent)
        match self.form, self.distance:
            case Form.OBJECT, _:
                every = 2.0 * max(across, down)
                return every, every, every, every
            case _, float(distance) if self.is_oblique:
                turn = math.radians(self.elevation)
                height, back = distance * math.sin(turn), distance * math.cos(turn)
                top = min(down, self.horizon_offset)
                far, near = (height / (height - edge * math.cos(turn)) for edge in (top, -down))
                return far * across, far * (back + top * math.sin(turn)) - back, far * across, back - near * (back - down * math.sin(turn))
            case _:
                return across, down, across, down

    @property
    def horizon_rows(self) -> int:
        """Top pixel rows lying beyond the oblique horizon cutoff."""
        seen = self.horizon_offset if self.bounds is None and Factor.WIDTH not in self.unknown else math.inf
        return max(0, math.ceil(self.rows * max(0.5 - seen / self.extent[1], 0.0)))

    @property
    def pitch(self) -> float | None:
        """Uniform pixel pitch in meters per pixel, or None for oblique, object, or unscaled views."""
        return None if self.is_oblique or self.form is Form.OBJECT or Factor.WIDTH in self.unknown else self.width / self.columns

    def position(self, x: float, y: float, /) -> tuple[float, float] | None:
        """Material coordinates in meters for a pixel point `(x, y)` from the top-left corner."""
        match self.pitch, self.origin:
            case float(pitch), (left, top):
                return left + x * pitch, top + y * pitch
            case _:
                return None

    @property
    def resolution(self) -> int:
        """Effective source pixels along the shorter side."""
        return min(*self.size, self.sampled)

    @property
    def source_bounds(self) -> tuple[float, float, float, float]:
        """Crop rectangle `(left, top, width, height)` in source pixel coordinates."""
        return self.bounds or (0.0, 0.0, float(self.columns), float(self.rows))

    @property
    def reduction(self) -> float:
        """Source pixels per displayed pixel."""
        return self.source_bounds[2] / self.columns

    def source_pixel(self, x: int, y: int, /) -> tuple[float, float]:
        """Pixel-center coordinates in the upright source image."""
        left, top, width, height = self.source_bounds
        return left + (x + 0.5) * width / self.columns - 0.5, top + (y + 0.5) * height / self.rows - 0.5

    def map_pixel_to(self, other: "Frame", x: int, y: int, /) -> tuple[int, int]:
        """Maps a pixel coordinate to another crop of the same source, clamped to its bounds."""
        (left, top, width, height), (across, down) = other.source_bounds, self.source_pixel(x, y)
        column, row = (across + 0.5 - left) * other.columns / width, (down + 0.5 - top) * other.rows / height
        return min(max(int(column), 0), other.columns - 1), min(max(int(row), 0), other.rows - 1)

    def cropped(self, region: tuple[float, float, float, float], size: tuple[int, int], /, *, crop: int = 0) -> "Frame":
        """Returns a sub-frame covering `region` resampled to `size`."""
        (x, y, wide, high), (columns, rows), (left, top, width, height) = region, size, self.source_bounds
        dx, dy = width / self.columns, height / self.rows
        bounds, sampled = (left + dx * x, top + dy * y, wide * dx, high * dy), round(self.resolution * min(wide, high) / min(self.size))
        return copy.replace(self, crop=crop or self.crop, columns=columns, rows=rows, bounds=bounds, sampled=sampled, origin=self.position(x, y), width=self.width * wide / self.columns)

    def reduced(self, share: float, /) -> "Frame":
        """Downsamples the full frame by `share` without enlarging."""
        columns, rows = (max(1, round(count * min(1.0, share))) for count in self.size)
        return self.cropped((0.0, 0.0, *self.size), (columns, rows))

    @property
    def fitted(self) -> "Frame":
        """Downsamples the frame to fit within `WHOLE_SIZE` pixels on its longest edge."""
        return self.reduced(WHOLE_SIZE / max(self.size))

    def crop_around(self, x: int, y: int, size: int = CROP_SIZE, /) -> "Frame":
        """Square crop of `size` pixels centered on `(x, y)`, fitted within `WHOLE_SIZE`."""
        side = min(size, *self.size)
        left, top = (max(0, min(at - side // 2, count - side)) for at, count in zip((x, y), self.size, strict=True))
        return self.cropped((left, top, side, side), (side, side)).fitted


# --- [VALUES] ---------------------------------------------------------------------------

STANDARD_LIGHTS: Final = tuple(Conditions(light=light) for light in Light)

# --- [OPERATIONS] -----------------------------------------------------------------------


def width_range_text(frames: Iterable[Frame], /) -> str:
    """Human-readable physical width range across frames with known width."""
    match sorted(frame.width for frame in frames if Factor.WIDTH not in frame.unknown):
        case [least, *_] as widths:
            return f"{' to '.join(dict.fromkeys(f'{width:.3g}' for width in (least, widths[-1])))} m across"
        case _:
            return ""


def view_conditions(view: View, lights: tuple[Conditions, ...] = STANDARD_LIGHTS, /, *, opaque: bool = False) -> tuple[Conditions, ...]:
    """Capture conditions for `view` across allowed lights, map channels, and settings."""
    shot = view.shot
    refused = frozenset(Light).difference(shot.lights).union((Light.TRANSMITTED,) if opaque and shot.form is Form.PANEL else ())
    return (
        *(copy.replace(held, view=view) for held in lights if shot.lights and held.light not in refused),
        *(Conditions(view=view, channel=channel) for channel in shot.channels),
        *(Conditions(view=view, setting=setting) for setting in shot.settings),
    )


def standard_frames(side: Side, views: Iterable[View], lights: tuple[Conditions, ...] = STANDARD_LIGHTS, /, *, thickness: float | None = None, pixels: int | None = None) -> Iterator[Frame]:
    """Generates standard frames for `views` ordered by condition, place, and clip frame."""
    for view in views:
        shot = view.shot
        count, size = max(1, round(shot.seconds * shot.rate)), (pixels, pixels) if pixels is not None and shot.pixels == (STILL_SIZE, STILL_SIZE) else shot.pixels
        for stated, place in product(view_conditions(view, lights, opaque=thickness is None), range(shot.places)):
            held = Conditions(width=shot.width or None, rate=shot.rate or None, thickness=thickness if stated.light == Light.TRANSMITTED else None)
            first = Frame.from_conditions(side, stated.with_defaults(held), size, place=place).with_rig(stated.lighting)
            yield from (copy.replace(first, index=index, time=index * shot.seconds / count, rate=shot.rate) for index in range(count))
