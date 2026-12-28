"""Clips to take of a scene, with its cameras, lamps, grounds and pieces as a person measures them."""

from collections.abc import Mapping
from enum import auto, StrEnum
import math
from typing import Annotated

from expression import Error, Ok
import msgspec
import numpy

from rasm.bindings.listing import named
from rasm.mahak.rubric.media import Medium
from rasm.mahak.views.shots import View
from rasm.rasters.color.colorimetry import blackbody, BT709_XYZ_TO_RGB
from rasm.records.faults import accumulated, converted_value, Fault, keyed, Outcome, Reason
from rasm.records.fields import Count, Finite, Name, NonNegative, Positive, Unit

# --- [TYPES] ----------------------------------------------------------------------------

type Point = tuple[Finite, Finite, Finite]
type Whole = Annotated[int, msgspec.Meta(ge=0)]


class Stated(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """A record a person writes, each length, time and temperature in the unit its key ends on. A scene has its second axis up and its third toward the camera."""


# --- [LAMPS]


class Lamp(Stated, frozen=True, kw_only=True, tag_field="kind", tag=str.lower):
    """A lamp of the color of a black body, white without a temperature."""

    temperature: Positive | None = msgspec.field(name="K", default=None)

    def shining(self, luminance: float, /, **shape: object) -> Mapping[str, object]:
        """The light at a luminance as the library takes it, without the blue below 0 of a body colder than 1900 K."""
        color = numpy.ones(3) if self.temperature is None else BT709_XYZ_TO_RGB @ blackbody(numpy.array([self.temperature]))[0]
        return {**shape, "radiance": tuple((luminance * color).clip(min=0.0).tolist())}


class Distant(Lamp, frozen=True, kw_only=True):
    """Light from far away: the degrees it stands above level and turns from the right toward the camera, the angle it covers and the lux on a surface facing it."""

    elevation: Annotated[float, msgspec.Meta(ge=-90.0, le=90.0)] = msgspec.field(name="elevation_deg")
    azimuth: Finite = msgspec.field(name="azimuth_deg")
    angle: Positive = msgspec.field(name="angle_deg", default=0.53)
    illuminance: NonNegative = msgspec.field(name="lx")

    @property
    def light(self) -> Mapping[str, object]:
        """What stands for it in a scene."""
        up, around, half = map(math.radians, (self.elevation, self.azimuth, 0.5 * self.angle))
        toward = math.cos(up) * math.cos(around), math.sin(up), math.cos(up) * math.sin(around)
        return self.shining(self.illuminance / (math.pi * math.sin(half) ** 2), shape="distant", center=toward, angular_radius=half)


class Faced(Lamp, frozen=True, kw_only=True):
    """A lamp that stands somewhere and looks at a point."""

    at: Point = msgspec.field(name="at_m")
    aim: Point = msgspec.field(name="aim_m", default=(0.0, 0.0, 0.0))

    def face(self, width: float, height: float, /) -> Mapping[str, object]:
        """Its middle and half its sides, upright unless it looks straight up or down."""
        ahead = numpy.subtract(self.aim, self.at) / math.dist(self.aim, self.at)
        across = numpy.cross((0.0, 1.0, 0.0) if abs(ahead[1]) < 1.0 - 1e-6 else (0.0, 0.0, 1.0), ahead)
        right = across / numpy.linalg.norm(across)
        return {"center": self.at, "across": tuple((0.5 * width * right).tolist()), "up": tuple((0.5 * height * numpy.cross(ahead, right)).tolist())}


class Panel(Faced, frozen=True, kw_only=True):
    """A soft lamp, its face as bright from every side."""

    size: tuple[Positive, Positive] = msgspec.field(name="size_m")
    luminance: NonNegative = msgspec.field(name="cd_m2")

    @property
    def light(self) -> Mapping[str, object]:
        """What stands for it in a scene."""
        return self.shining(self.luminance, shape="rectangle", **self.face(*self.size))


class Spot(Faced, frozen=True, kw_only=True):
    """A round lamp by its lumens and the angle across which it falls to half its candela, 120 degrees for a face as bright from every side."""

    diameter: Positive = msgspec.field(name="diameter_m")
    beam: Annotated[float, msgspec.Meta(gt=0.0, le=120.0)] = msgspec.field(name="beam_deg")
    flux: NonNegative = msgspec.field(name="lm")

    @property
    def light(self) -> Mapping[str, object]:
        """What stands for it in a scene."""
        focus = max(math.log(0.5) / math.log(math.cos(math.radians(0.5 * self.beam))) - 1.0, 0.0)
        luminance = self.flux * (focus + 2.0) / (2.0 * math.pi * math.pi * (0.5 * self.diameter) ** 2)
        return self.shining(luminance, shape="ellipse", focus=focus, **self.face(self.diameter, self.diameter))


# --- [TAKES]


class Footage(Stated, frozen=True, kw_only=True):
    """Numbered pictures, as `reel.%04d.exr`, from the first and with every so many. Footage with a last one runs back from there, and on."""

    pictures: Annotated[str, msgspec.Meta(pattern=r"^[^%]*%\d*d[^%]*$")]
    first: Whole = 0
    last: Whole | None = None
    every: Count = 1

    def picture(self, index: int, /) -> str:
        """The one beside a picture of the clip."""
        run, turn = index * self.every, None if self.last is None else 2 * (self.last - self.first) or 1
        return self.pictures % (self.first + (run if turn is None else min(run % turn, turn - run % turn)))


type Ground = Unit | Name | Footage
type Grounds = Mapping[str, Ground | Annotated[tuple[Ground, ...], msgspec.Meta(min_length=1)]]


class Reel(Stated, frozen=True, kw_only=True):
    """A ground as a scene takes it, some pictures `ago`. The picture before the first is the one after it."""

    ground: Ground
    ago: Whole = 0

    def shown(self, index: int, /) -> float | str:
        """Its light, or the path of its picture, beside a picture of the clip."""
        return self.ground.picture(abs(index - self.ago)) if isinstance(self.ground, Footage) else self.ground


class Gate(msgspec.Struct, frozen=True, kw_only=True):
    """A film by the frames it runs through its gate in a second, and the moment it sticks there, for a `length` of seconds or 0 for good."""

    rate: float
    start: float = math.inf
    length: float = 0.0

    def moment(self, time: float, /) -> float:
        """Moment the frame in the gate was taken at. One up to 1/256 of a frame early is there already, as in the library."""
        run = time - min(max(time - self.start, 0.0), self.length or math.inf)
        return math.floor(run * self.rate + 1.0 / 256.0) / self.rate


class Camera(Stated, frozen=True, kw_only=True):
    """Where a clip is taken from: the point its middle looks at, the meters it spans there, the degrees it looks up and to the right and the focal length in widths of its pixels, none for what fills its frame as a page does.

    `grounds` stand behind this camera alone, in place of those of the take with the same key.
    """

    aim: Point = msgspec.field(name="aim_m", default=(0.0, 0.0, 0.0))
    pitch: Annotated[float, msgspec.Meta(ge=-90.0, le=90.0)] = msgspec.field(name="pitch_deg", default=0.0)
    yaw: Finite = msgspec.field(name="yaw_deg", default=0.0)
    focal: Positive | None = msgspec.field(name="focal_px", default=None)
    width: Positive | None = msgspec.field(name="width_m", default=None)
    grounds: Grounds = {}

    def distance(self, columns: int, /) -> float | None:
        """Meters to the point it looks at, none where the picture is the thing itself."""
        return None if self.focal is None or self.width is None else self.focal * self.width / columns

    def view(self, size: tuple[int, int], pixel_shape: float, /) -> Outcome[Mapping[str, object]]:
        """What stands for it in a scene, its pose by its right, up and back and the place it stands."""
        (columns, rows), distance = size, self.distance(size[0])
        if self.focal is None or distance is None:
            return Error(Fault.of(Reason.UNMET, "camera", member="focal_px and width_m"))
        (sine, cosine), (left, ahead) = ((math.sin(angle), math.cos(angle)) for angle in map(math.radians, (self.pitch, self.yaw)))
        back = -cosine * left, -sine, cosine * ahead
        eye = tuple(place + distance * axis for place, axis in zip(self.aim, back, strict=True))
        pose = (ahead, 0.0, left, 0.0), (-sine * left, cosine, sine * ahead, 0.0), (*back, 0.0), (*eye, 1.0)
        lens = {"kind": "rectilinear", "width": columns, "height": rows, "size": (columns / self.focal, rows / self.focal / pixel_shape)}
        return Ok({"camera": {"view_to_world": {"rows": pose}, "lens": lens}, "depth": {"scale": 1.0}})


class Reached(Stated, frozen=True, kw_only=True):
    """The moment a quantity of a solver first passes a level above a height, as smoke that has risen so far."""

    solver: Name
    field: Name
    level: Finite
    height: Finite = msgspec.field(name="height_m")
    within: Positive = msgspec.field(name="within_s", default=30.0)


class ColorDecision(Stated, frozen=True, kw_only=True):
    """What a colorist or a scanner did to finished light with its white at 1, as an ASC color decision list states it."""

    slope: tuple[NonNegative, NonNegative, NonNegative] = (1.0, 1.0, 1.0)
    offset: Point = (0.0, 0.0, 0.0)
    power: tuple[Positive, Positive, Positive] = (1.0, 1.0, 1.0)
    saturation: NonNegative = 1.0


class Transfer(StrEnum):
    """What the numbers of a finished picture are: light, which is stored with the sRGB curve, or the codes of a signal, stored as they come."""

    LIGHT = auto()
    CODES = auto()


class Take(Stated, frozen=True, kw_only=True):
    """Clips of a scene by each camera over each ground, all of one run and named by their keys.

    `size` is columns and rows, `pixel_shape` the width of a pixel over its height, and `white` the luminance shown as 1.
    A ground is a level of light with white at 1, the path of a picture or footage, and covers the frame around its
    middle, as do the `reels` a scene takes by their names. `pieces` counts the runs, every one with a number of its own and with the next of the grounds where one key
    lists several. `changes` states values of the scene otherwise by their places, as
    `layers[0].record.process.camera.stock.base`. The clip begins at a moment of the scene, in seconds or once a
    quantity has reached a height, and `slowdown` is how many times slower than life it plays. `grade` is the correction
    light is stored with. A picture smaller than the clip lies `inset` columns and rows in from its first corner, and
    `foot` counts rows at the lower edge left black, as where a reference was cut. Moments in `stills` are kept beside
    the clip as the scene draws them, before either.
    """

    view: View
    size: tuple[Count, Count]
    pixel_shape: Positive = 1.0
    rate: Positive = msgspec.field(name="fps")
    seconds: Positive
    white: Positive = msgspec.field(name="white_cd_m2", default=1.0)
    cameras: Annotated[Mapping[str, Camera], msgspec.Meta(min_length=1)] = msgspec.field(default_factory=lambda: {"": Camera()})
    grounds: Annotated[Grounds, msgspec.Meta(min_length=1)] = msgspec.field(default_factory=lambda: {"": 0.0})
    reels: Mapping[Name, Ground] = {}
    pieces: Count = 1
    changes: Mapping[str, object] = {}
    begins: NonNegative | Reached = 0.0
    slowdown: Positive = 1.0
    transfer: Transfer = Transfer.LIGHT
    grade: ColorDecision | None = None
    inset: tuple[Whole, Whole] = msgspec.field(name="inset_px", default=(0, 0))
    foot: Whole = msgspec.field(name="foot_px", default=0)
    stills: tuple[NonNegative, ...] = msgspec.field(name="stills_s", default=())
    reference: str = ""

    @property
    def count(self) -> int:
        """Pictures of a clip."""
        return max(1, round(self.seconds * self.rate))

    @property
    def step(self) -> float:
        """Seconds of the scene from one picture to the next."""
        return 1.0 / (self.rate * self.slowdown)

    @property
    def clock(self) -> Mapping[str, object]:
        """What moves a scene on: the moment of each picture and of the one before it, after it for the first, the pictures counted from 0 and the seconds between two."""
        lines = {"time": ((0.0, 0.0), (1.0, 1.0)), "before": ((0.0, self.step), (self.step, 0.0), (2.0 * self.step, self.step)), "index": ((0.0, 0), (self.step, 1))}
        return {"step": self.step, **{name: {"keyframes": keyframes, "extrapolation": "linear"} for name, keyframes in lines.items()}}

    def behind(self, camera: Camera, piece: int, /) -> Mapping[str, Ground]:
        """What stands behind a camera in one run, counted from 1, by key."""
        held = {**self.grounds, **camera.grounds}
        return {name: ground[(piece - 1) % len(ground)] if isinstance(ground, tuple) else ground for name, ground in held.items()}

    def running(self, ground: Ground, /) -> Mapping[str, Reel]:
        """The reels of a clip by the names a scene takes them by."""
        held = {"ground": ground, **self.reels}
        return {**{name: Reel(ground=reel) for name, reel in held.items()}, **{f"{name}_before": Reel(ground=reel, ago=1) for name, reel in held.items()}}


class Shoot(Stated, frozen=True, kw_only=True):
    """A scene and every clip taken of it.

    `scene` holds the solvers and layers of a scene document. What a take decides stands in it as `{"take": "camera"}`,
    `"ground"` or another reel by its name, each also with `_before` for its picture before, `"piece"` for the number of
    the run, or `"time"`, `"before"`, `"index"` and `"step"` of its pictures, and a lamp as `{"lamp": ...}`. A picture
    given to a layer as `{"light": ...}` is the light its display codes stand for, and as `{"codes": ...}` the codes of
    its light. Film is given what the frame in its gate was taken of. `measured` and `estimated` tell a reader which
    values others measured, and `waits` names what the libraries cannot do yet.
    """

    name: Name
    medium: Medium
    scene: Mapping[str, object]
    takes: Annotated[Mapping[str, Take], msgspec.Meta(min_length=1)]
    waits: str = ""
    measured: Mapping[str, object] = {}
    estimated: tuple[str, ...] = ()

    def varied(self, take: Take, /) -> bool:
        """Whether two runs of a take differ."""
        return b'{"take":"piece"}' in msgspec.json.encode((self.scene, take.changes)) or any(isinstance(ground, tuple) for held in (take, *take.cameras.values()) for ground in held.grounds.values())


# --- [OPERATIONS] -----------------------------------------------------------------------


def filled(value: object, supplies: Mapping[str, Outcome[object]], place: str, clip: str = "", /) -> Outcome[object]:
    """Puts what a take decides and the light of each lamp in their places in a scene. Layers are named by the clip they draw for."""
    match value:
        case {"take": str(name)}:
            return named(supplies, name, place).bind(lambda supply: supply)
        case {"lamp": stated}:
            return converted_value(Distant | Panel | Spot, place, stated).map(lambda lamp: lamp.light)
        case {"layer": str(name)}:
            return Ok({**value, "layer": f"{clip}/{name}"})
        case dict():
            return keyed((name, filled(part, supplies, f"{place}.{name}", clip)) for name, part in value.items())
        case list() | tuple():
            return accumulated(filled(part, supplies, f"{place}[{index}]", clip) for index, part in enumerate(value))
        case _:
            return Ok(value)
