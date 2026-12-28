"""A shoot supplies cameras, lighting and background plates to a scene."""

from collections.abc import Mapping
from enum import auto, StrEnum
import math
from typing import Annotated

from expression import Error, Ok
import msgspec
import numpy

from rasm.mahak.rubric.media import Medium
from rasm.mahak.views.shots import View
from rasm.rasters.color.colorimetry import blackbody, BT709_XYZ_TO_RGB
from rasm.records.faults import accumulated, converted_value, Fault, keyed, named, Outcome, Reason
from rasm.records.fields import Count, Finite, Name, NonNegative, Positive, Unit

# --- [TYPES] ----------------------------------------------------------------------------

type _Point = tuple[Finite, Finite, Finite]
type _Whole = Annotated[int, msgspec.Meta(ge=0)]


class _ShootRecord(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    pass


# --- [LAMPS]


class _Lamp(_ShootRecord, frozen=True, kw_only=True, tag_field="kind"):
    temperature: Positive | None = msgspec.field(name="K", default=None)

    def radiance(self, luminance: float, /, **shape: object) -> Mapping[str, object]:
        color = numpy.ones(3) if self.temperature is None else BT709_XYZ_TO_RGB @ blackbody(numpy.array([self.temperature]))[0]
        return {**shape, "radiance": tuple((luminance * color).clip(min=0.0).tolist())}


class _DistantLight(_Lamp, frozen=True, kw_only=True, tag="distant"):
    elevation: Annotated[float, msgspec.Meta(ge=-90.0, le=90.0)] = msgspec.field(name="elevation_deg")
    azimuth: Finite = msgspec.field(name="azimuth_deg")
    angle: Positive = msgspec.field(name="angle_deg", default=0.53)
    illuminance: NonNegative = msgspec.field(name="lx")

    @property
    def light(self) -> Mapping[str, object]:
        up, around, half = map(math.radians, (self.elevation, self.azimuth, 0.5 * self.angle))
        toward = math.cos(up) * math.cos(around), math.sin(up), math.cos(up) * math.sin(around)
        return self.radiance(self.illuminance / (math.pi * math.sin(half) ** 2), shape="distant", center=toward, angular_radius=half)


class _PositionedLight(_Lamp, frozen=True, kw_only=True):
    at: _Point = msgspec.field(name="at_m")
    aim: _Point = msgspec.field(name="aim_m", default=(0.0, 0.0, 0.0))

    def axes(self, width: float, height: float, /) -> Mapping[str, object]:
        ahead = numpy.subtract(self.aim, self.at) / math.dist(self.aim, self.at)
        across = numpy.cross((0.0, 1.0, 0.0) if abs(ahead[1]) < 1.0 - 1e-6 else (0.0, 0.0, 1.0), ahead)
        right = across / numpy.linalg.norm(across)
        return {"center": self.at, "across": tuple((0.5 * width * right).tolist()), "up": tuple((0.5 * height * numpy.cross(ahead, right)).tolist())}


class _PanelLight(_PositionedLight, frozen=True, kw_only=True, tag="panel"):
    size: tuple[Positive, Positive] = msgspec.field(name="size_m")
    luminance: NonNegative = msgspec.field(name="cd_m2")

    @property
    def light(self) -> Mapping[str, object]:
        return self.radiance(self.luminance, shape="rectangle", **self.axes(*self.size))


class _SpotLight(_PositionedLight, frozen=True, kw_only=True, tag="spot"):
    diameter: Positive = msgspec.field(name="diameter_m")
    beam: Annotated[float, msgspec.Meta(gt=0.0, le=120.0)] = msgspec.field(name="beam_deg")
    flux: NonNegative = msgspec.field(name="lm")

    @property
    def light(self) -> Mapping[str, object]:
        focus = max(math.log(0.5) / math.log(math.cos(math.radians(0.5 * self.beam))) - 1.0, 0.0)
        luminance = self.flux * (focus + 2.0) / (2.0 * math.pi * math.pi * (0.5 * self.diameter) ** 2)
        return self.radiance(luminance, shape="ellipse", focus=focus, **self.axes(self.diameter, self.diameter))


# --- [TAKES]


class _Footage(_ShootRecord, frozen=True, kw_only=True):
    pictures: Annotated[str, msgspec.Meta(pattern=r"^[^%]*%\d*d[^%]*$")]
    first: _Whole = 0
    last: _Whole | None = None
    every: Count = 1

    def frame_path(self, index: int, /) -> str:
        offset = index * self.every
        if self.last is not None:
            span = self.last - self.first
            offset = span - abs(span - offset % (2 * span or 1))
        return self.pictures % (self.first + offset)


type Ground = Unit | Name | _Footage
type _Grounds = Mapping[str, Ground | Annotated[tuple[Ground, ...], msgspec.Meta(min_length=1)]]


class Reel(_ShootRecord, frozen=True, kw_only=True):
    """A plate delayed by `ago` frames, reflected at the start of the take."""

    ground: Ground
    ago: _Whole = 0

    def source_at(self, index: int, /) -> float | str:
        """The first frame has index zero."""
        return self.ground.frame_path(abs(index - self.ago)) if isinstance(self.ground, _Footage) else self.ground


class Camera(_ShootRecord, frozen=True, kw_only=True):
    """Focal length is in pixels and width spans the aim plane in meters."""

    aim: _Point = msgspec.field(name="aim_m", default=(0.0, 0.0, 0.0))
    pitch: Annotated[float, msgspec.Meta(ge=-90.0, le=90.0)] = msgspec.field(name="pitch_deg", default=0.0)
    yaw: Finite = msgspec.field(name="yaw_deg", default=0.0)
    focal: Positive | None = msgspec.field(name="focal_px", default=None)
    width: Positive | None = msgspec.field(name="width_m", default=None)
    grounds: _Grounds = {}

    def distance(self, columns: int, /) -> float | None:
        """Distance in meters from the camera to `aim`, or None when focal length or width is omitted."""
        return None if self.focal is None or self.width is None else self.focal * self.width / columns

    def scene_view(self, size: tuple[int, int], pixel_shape: float, /) -> Outcome[Mapping[str, object]]:
        """Rectilinear camera pose and lens document for the visual effects scene."""
        (columns, rows), distance = size, self.distance(size[0])
        if self.focal is None or distance is None:
            return Error(Fault.of(Reason.UNMET, "camera", member="focal_px and width_m"))
        (sine, cosine), (left, ahead) = ((math.sin(angle), math.cos(angle)) for angle in map(math.radians, (self.pitch, self.yaw)))
        back = -cosine * left, -sine, cosine * ahead
        eye = tuple(place + distance * axis for place, axis in zip(self.aim, back, strict=True))
        pose = (ahead, 0.0, left, 0.0), (-sine * left, cosine, sine * ahead, 0.0), (*back, 0.0), (*eye, 1.0)
        lens = {"kind": "rectilinear", "width": columns, "height": rows, "size": (columns / self.focal, rows / self.focal / pixel_shape)}
        return Ok({"camera": {"view_to_world": {"rows": pose}, "lens": lens}, "depth": {"scale": 1.0}})


class StartTrigger(_ShootRecord, frozen=True, kw_only=True):
    """The first field sample above the level and height starts the clip."""

    solver: Name
    field: Name
    level: Finite
    height: Finite = msgspec.field(name="height_m")
    within: Positive = msgspec.field(name="within_s", default=30.0)


class ColorDecision(_ShootRecord, frozen=True, kw_only=True):
    """ASC Color Decision List parameters applied to unit-white linear light."""

    slope: tuple[NonNegative, NonNegative, NonNegative] = (1.0, 1.0, 1.0)
    offset: _Point = (0.0, 0.0, 0.0)
    power: tuple[Positive, Positive, Positive] = (1.0, 1.0, 1.0)
    saturation: NonNegative = 1.0


class Transfer(StrEnum):
    """Output encoding: linear light with CDL + sRGB transfer, or direct signal codes."""

    LIGHT = auto()
    CODES = auto()


class Take(_ShootRecord, frozen=True, kw_only=True):
    """Each piece plays once across all cameras and backgrounds."""

    view: View
    size: tuple[Count, Count]
    pixel_shape: Positive = 1.0
    rate: Positive = msgspec.field(name="fps")
    seconds: Positive
    white: Positive = msgspec.field(name="white_cd_m2", default=1.0)
    cameras: Annotated[Mapping[str, Camera], msgspec.Meta(min_length=1)] = msgspec.field(default_factory=lambda: {"": Camera()})
    grounds: Annotated[_Grounds, msgspec.Meta(min_length=1)] = msgspec.field(default_factory=lambda: {"": 0.0})
    reels: Mapping[Name, Ground] = {}
    pieces: Count = 1
    changes: Mapping[str, object] = {}
    begins: NonNegative | StartTrigger = 0.0
    slowdown: Positive = 1.0
    transfer: Transfer = Transfer.LIGHT
    grade: ColorDecision = ColorDecision()
    inset: tuple[_Whole, _Whole] = msgspec.field(name="inset_px", default=(0, 0))
    foot: _Whole = msgspec.field(name="foot_px", default=0)
    stills: tuple[NonNegative, ...] = msgspec.field(name="stills_s", default=())
    reference: str = ""

    @property
    def count(self) -> int:
        """Even a subframe duration yields one picture."""
        return max(1, round(self.seconds * self.rate))

    @property
    def step(self) -> float:
        """Simulation seconds elapsed per output frame."""
        return 1.0 / (self.rate * self.slowdown)

    @property
    def clock(self) -> Mapping[str, object]:
        """Keyframe tracks supplying simulation `time`, `before`, `index`, and `step`."""
        lines = {"time": ((0.0, 0.0), (1.0, 1.0)), "before": ((0.0, self.step), (self.step, 0.0), (2.0 * self.step, self.step)), "index": ((0.0, 0), (self.step, 1))}
        return {"step": self.step, **{name: {"keyframes": keyframes, "extrapolation": "linear"} for name, keyframes in lines.items()}}

    def grounds_for(self, camera: Camera, piece: int, /) -> Mapping[str, Ground]:
        """Camera overrides take precedence. Pieces cycle through plates starting at one."""
        held = {**self.grounds, **camera.grounds}
        return {name: ground if isinstance(ground, float | int | str | _Footage) else ground[(piece - 1) % len(ground)] for name, ground in held.items()}

    def reels_for(self, ground: Ground, /) -> Mapping[str, Reel]:
        """The previous frame of each plate is available under its `_before` name."""
        held = {"ground": ground, **self.reels}
        return {f"{name}{suffix}": Reel(ground=reel, ago=ago) for ago, suffix in enumerate(("", "_before")) for name, reel in held.items()}


class Shoot(_ShootRecord, frozen=True, kw_only=True):
    """Scene template and named takes captured for one subject."""

    name: Name
    medium: Medium
    scene: Mapping[str, object]
    takes: Annotated[Mapping[str, Take], msgspec.Meta(min_length=1)]
    waits: str = ""
    measured: Mapping[str, object] = {}
    estimated: tuple[str, ...] = ()

    def varies_per_piece(self, take: Take, /) -> bool:
        """Whether consecutive pieces of `take` differ by piece index or ground sequence."""

        def uses_piece(value: object, /) -> bool:
            match value:
                case {"take": str(name)}:
                    return name == "piece"
                case dict():
                    return any(map(uses_piece, value.values()))
                case list() | tuple():
                    return any(map(uses_piece, value))
                case _:
                    return False

        return uses_piece((self.scene, take.changes)) or any(isinstance(ground, tuple) for held in (take, *take.cameras.values()) for ground in held.grounds.values())


# --- [OPERATIONS] -----------------------------------------------------------------------


def resolve_scene(value: object, supplies: Mapping[str, Outcome[object]], place: str, clip: str = "", /) -> Outcome[object]:
    """Substitutes `take`, `lamp`, and `layer` placeholders throughout a scene document."""
    match value:
        case {"take": str(name)}:
            return named(place, name, supplies).bind(lambda supply: supply)
        case {"lamp": stated}:
            return converted_value(_DistantLight | _PanelLight | _SpotLight, place, stated).map(lambda lamp: lamp.light)
        case {"layer": str(name)}:
            return Ok({**value, "layer": f"{clip}/{name}"})
        case dict():
            return keyed((name, resolve_scene(part, supplies, f"{place}.{name}", clip)) for name, part in value.items())
        case list() | tuple():
            return accumulated(resolve_scene(part, supplies, f"{place}[{index}]", clip) for index, part in enumerate(value))
        case _:
            return Ok(value)
