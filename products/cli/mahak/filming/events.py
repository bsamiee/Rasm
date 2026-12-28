"""What happens before a camera or on its film, stated as a person measures it: a flow, a haze, falling rain, a burning page or a film stock, and the clips taken of it."""

from collections.abc import Mapping
from functools import partial
import math
from pathlib import Path
from typing import Annotated, Self

from expression import Error
from expression.extra.result import catch
import msgspec

from rasm.mahak.rubric.media import Medium
from rasm.mahak.views.shots import View
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Count, Finite, Name, NonNegative, Positive, Unit
from rasm.records.files import RecordFile

# --- [TYPES] ----------------------------------------------------------------------------

type Point = tuple[Finite, Finite, Finite]
type Extent = tuple[Positive, Positive, Positive]
type Span = tuple[NonNegative, Positive]
type Share = tuple[Unit, Unit, Unit]


class Stated(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """A record a person writes, each length, time and temperature in the SI unit its key ends on. The scene stands on its origin, its second axis up and its third toward the camera."""


# --- [LIGHT]


class Distant(Stated, frozen=True, kw_only=True, tag="distant", tag_field="kind"):
    """Light from far away, by the degrees it stands above level and turns from the camera's right toward its side, the angle it covers and the lux on a surface facing it."""

    elevation: Annotated[float, msgspec.Meta(ge=-90.0, le=90.0)] = msgspec.field(name="elevation_deg")
    azimuth: Finite = msgspec.field(name="azimuth_deg")
    angle: Positive = msgspec.field(name="angle_deg", default=0.53)
    illuminance: NonNegative = msgspec.field(name="lx")
    temperature: Positive | None = msgspec.field(name="K", default=None)

    @property
    def toward(self) -> Point:
        """Unit direction to the light."""
        up, around = math.radians(self.elevation), math.radians(self.azimuth)
        return math.cos(up) * math.cos(around), math.sin(up), math.cos(up) * math.sin(around)


class Panel(Stated, frozen=True, kw_only=True, tag="panel", tag_field="kind"):
    """A soft lamp with an even face of a width and height, which stands somewhere and looks at a point."""

    at: Point = msgspec.field(name="at_m")
    aim: Point = msgspec.field(name="aim_m")
    size: tuple[Positive, Positive] = msgspec.field(name="size_m")
    luminance: NonNegative = msgspec.field(name="cd_m2")
    temperature: Positive | None = msgspec.field(name="K", default=None)


class Spot(Stated, frozen=True, kw_only=True, tag="spot", tag_field="kind"):
    """A lamp with a round face that sends its lumens into a beam, whose full angle runs between the edges of half the light."""

    at: Point = msgspec.field(name="at_m")
    aim: Point = msgspec.field(name="aim_m")
    diameter: Positive = msgspec.field(name="diameter_m")
    angle: Annotated[float, msgspec.Meta(gt=0.0, lt=180.0)] = msgspec.field(name="full_angle_deg")
    flux: NonNegative = msgspec.field(name="lm")
    temperature: Positive | None = msgspec.field(name="K", default=None)


class Lighting(Stated, frozen=True, kw_only=True):
    """The lamps of a scene and the mean luminance of what surrounds it, from above and from below. A lamp without a temperature is white."""

    lamps: tuple[Distant | Panel | Spot, ...] = ()
    above: NonNegative = msgspec.field(name="above_cd_m2", default=0.0)
    below: NonNegative = msgspec.field(name="below_cd_m2", default=0.0)


# --- [MATTER]


class Air(Stated, frozen=True, kw_only=True):
    """The still air of a room."""

    temperature: Positive = msgspec.field(name="K", default=293.0)
    density: Positive = msgspec.field(name="kg_m3", default=1.204)
    oxygen: Unit = 0.232
    viscosity: Positive = msgspec.field(name="viscosity_m2_s", default=1.516e-5)


class Eddies(Stated, frozen=True, kw_only=True):
    """The unrest of air no person stirs, by the push it gives, the size of an eddy and the time one lasts. Each piece of a flow draws its own."""

    push: Positive = msgspec.field(name="push_m_s2")
    size: Positive = msgspec.field(name="size_m")
    life: Positive = msgspec.field(name="life_s")


class Smoke(Stated, frozen=True, kw_only=True):
    """What the air holds: the light a kilogram takes away, how that falls with wavelength, the share of it sent on and how far forward."""

    extinction: Positive = msgspec.field(name="extinction_m2_kg")
    exponent: NonNegative = 0.0
    albedo: Share = (0.99, 0.99, 0.99)
    asymmetry: Annotated[float, msgspec.Meta(ge=-1.0, le=1.0)] = 0.0


class Band(Stated, frozen=True, kw_only=True):
    """Light an excited molecule gives, by its wavelength, the deviation from it and the joules for each kilogram of fuel burned."""

    center: Positive = msgspec.field(name="nm")
    deviation: Positive = msgspec.field(name="deviation_nm")
    energy: NonNegative = msgspec.field(name="J_kg")


class Fuel(Stated, frozen=True, kw_only=True):
    """A gas that burns, by its heat, its weight over that of air, the mass of oxygen it takes, and how it lights, burns and turns to soot.

    `mixing` is the time fuel and air take to mix before they burn, in turns of the smallest eddy the flow resolves.
    """

    heat: Positive = msgspec.field(name="heat_J_kg")
    capacity: Positive = msgspec.field(name="heat_capacity_J_kg_K", default=1200.0)
    weight: Positive = msgspec.field(name="weight_over_air", default=1.0)
    oxygen: Positive
    mixing: NonNegative = msgspec.field(name="mixing_turns", default=1.0)
    ignition: Positive = msgspec.field(name="ignition_K")
    activation: Positive = msgspec.field(name="activation_K", default=9000.0)
    rate: Positive = msgspec.field(name="rate_per_s", default=200.0)
    soot: Unit = msgspec.field(name="soot_yield", default=0.0)
    sooting: NonNegative = msgspec.field(name="soot_growth_per_s", default=0.0)
    burnout: NonNegative = msgspec.field(name="soot_burning_per_s", default=0.0)
    absorption: NonNegative = msgspec.field(name="gas_absorption_per_m", default=0.0)
    bands: Annotated[tuple[Band, ...], msgspec.Meta(max_length=4)] = ()


# --- [SOURCES]


class Vent(Stated, frozen=True, kw_only=True, tag="vent", tag_field="kind"):
    """A round opening in the floor whose air is warmer than the room and holds smoke."""

    at: Point = msgspec.field(name="at_m", default=(0.0, 0.0, 0.0))
    diameter: Positive = msgspec.field(name="diameter_m")
    excess: NonNegative = msgspec.field(name="excess_K")
    smoke: NonNegative = msgspec.field(name="smoke_kg_m3")
    speed: NonNegative = msgspec.field(name="speed_m_s", default=0.0)
    active: Span = msgspec.field(name="on_s")


class Burner(Stated, frozen=True, kw_only=True, tag="burner", tag_field="kind"):
    """A round bed fuel rises from, by the mass that leaves a square meter in a second, lit by a hot ball over its middle."""

    at: Point = msgspec.field(name="at_m", default=(0.0, 0.0, 0.0))
    diameter: Positive = msgspec.field(name="diameter_m")
    flux: Positive = msgspec.field(name="fuel_kg_m2_s")
    active: Span = msgspec.field(name="on_s")
    pilot: Positive = msgspec.field(name="pilot_K", default=1800.0)
    lighting: Positive = msgspec.field(name="pilot_s", default=0.5)

    @property
    def fed(self) -> float:
        """Kilograms of fuel a second from the whole bed."""
        return self.flux * math.pi * (0.5 * self.diameter) ** 2


# --- [FILM]


class Strip(Stated, frozen=True, kw_only=True):
    """One film by its trade name: how it is exposed and developed, the grain it shows, and what age and handling left on it.

    `light` is the color temperature it is exposed by, that of its balance if left out. `grain` stands against what a
    diffuse densitometer reads, about 1.3 for dyes and 1.6 for silver under a collimated lamp. `fading` is the share of
    cyan, magenta and yellow dye lost, `stain` the yellow density age leaves, and `marks` the number of each kind on a
    square centimeter.
    """

    stock: Name
    exposure: Finite = msgspec.field(name="exposure_stops", default=0.0)
    light: Positive | None = msgspec.field(name="light_K", default=None)
    push: Finite = msgspec.field(name="push_stops", default=0.0)
    grain: NonNegative = 1.0
    fading: Share = (0.0, 0.0, 0.0)
    stain: NonNegative = msgspec.field(name="stain_density", default=0.0)
    marks: Mapping[str, NonNegative] = msgspec.field(name="marks_per_cm2", default_factory=dict)


class Gate(Stated, frozen=True, kw_only=True):
    """The gate a film runs through, by the machine it belongs to. `weave` is the deviation of the picture across and along the film, and `marks` the number of each kind that sits in it on a square centimeter."""

    machine: Name
    weave: tuple[NonNegative, NonNegative] | None = msgspec.field(name="weave_m", default=None)
    marks: Mapping[str, NonNegative] = msgspec.field(name="marks_per_cm2", default_factory=dict)


class Stuck(Stated, frozen=True, kw_only=True):
    """Film that sticks in the machine that shows it, to the end of the clip if no length is stated. It creeps on at first and comes to rest, and `burn` names how the lamp eats into it."""

    start: NonNegative = msgspec.field(name="at_s")
    length: NonNegative = msgspec.field(name="for_s", default=0.0)
    creep: Finite = msgspec.field(name="creep_m_s", default=0.0)
    settling: NonNegative = msgspec.field(name="settling_s", default=0.0)
    burn: Name | None = None


# --- [EVENTS]


class Flow(Stated, frozen=True, kw_only=True, tag="flow", tag_field="kind"):
    """Warm air, smoke or fire that rises through a box with a floor, its other sides open. `cell` is the side of a velocity cell, and `refinement` counts the cells of matter along it."""

    box: Extent = msgspec.field(name="box_m")
    cell: Positive = msgspec.field(name="cell_m")
    refinement: Annotated[int, msgspec.Meta(ge=1, le=8)] = 1
    air: Air = Air()
    sources: Annotated[tuple[Vent | Burner, ...], msgspec.Meta(min_length=1)]
    smoke: Smoke
    fuel: Fuel | None = None
    eddies: Eddies | None = None
    lighting: Lighting = Lighting()

    @property
    def varied(self) -> bool:
        """Whether two pieces differ."""
        return self.eddies is not None

    @property
    def cells(self) -> tuple[int, int, int]:
        """Cells of matter along each axis of the box."""
        across, up, deep = (max(1, round(side / self.cell)) * self.refinement for side in self.box)
        return across, up, deep


class Haze(Stated, frozen=True, kw_only=True, tag="haze", tag_field="kind"):
    """Thin smoke that fills a room and drifts, seen by the lamps that shine through it. `variation` is the deviation of its density over the mean, in patches of one size."""

    box: Extent = msgspec.field(name="box_m")
    extinction: Positive = msgspec.field(name="extinction_per_m")
    albedo: Share = (0.99, 0.99, 0.99)
    asymmetry: Annotated[float, msgspec.Meta(ge=-1.0, le=1.0)] = 0.0
    variation: NonNegative = 0.0
    patch: Positive = msgspec.field(name="patch_m", default=1.0)
    drift: Point = msgspec.field(name="drift_m_s", default=(0.0, 0.0, 0.0))
    lighting: Lighting

    @property
    def varied(self) -> bool:
        """Whether two pieces differ."""
        return self.variation > 0.0


class Rain(Stated, frozen=True, kw_only=True, tag="rain", tag_field="kind"):
    """Rain between two distances from the camera, by the depth of water level ground receives in an hour, the wind that leans it and the time the shutter is open."""

    fall: Positive = msgspec.field(name="mm_h")
    wind: Point = msgspec.field(name="wind_m_s", default=(0.0, 0.0, 0.0))
    nearest: Positive = msgspec.field(name="nearest_m")
    farthest: Positive = msgspec.field(name="farthest_m")
    shutter: Positive = msgspec.field(name="shutter_s")
    lighting: Lighting = Lighting()


class Burning(Stated, frozen=True, kw_only=True, tag="burning", tag_field="kind"):
    """A picture on paper that burns away and uncovers the ground behind it, its front crossing the frame at one speed.

    Ahead of the front the paper browns over one width, behind it lies a band of char, and a narrow band of embers
    runs where it gives way. `glow` is their light over that of white paper.
    """

    picture: Name
    speed: Positive = msgspec.field(name="front_m_s")
    browning: Positive = msgspec.field(name="browning_m")
    char: Positive = msgspec.field(name="char_m")
    embers: Positive = msgspec.field(name="embers_m")
    temperature: Positive = msgspec.field(name="embers_K", default=1100.0)
    glow: NonNegative = msgspec.field(name="embers_whites")
    fibers: Positive = msgspec.field(name="fibers_m", default=0.002)


class Film(Stated, frozen=True, kw_only=True, tag="film", tag_field="kind"):
    """Its grounds photographed on film and seen from it, a gray card of 0.18 metered as middle gray. Each piece is a strip of its own.

    `gauge` goes by its trade name, and `picture` is the width and height the camera exposes where they depart from it.
    Without a print the camera film itself is seen, as a slide is. `lamp` and `lens` are the light it is seen by and the
    deviation of the spot the lens of that machine draws on the film.
    """

    gauge: Name
    picture: tuple[Positive, Positive] | None = msgspec.field(name="picture_m", default=None)
    camera: Strip
    printed: Strip | None = msgspec.field(name="print", default=None)
    taking: Gate = Gate(machine="camera")
    showing: Gate = Gate(machine="scanner")
    stuck: Stuck | None = None
    lamp: Positive | None = msgspec.field(name="lamp_K", default=None)
    lens: NonNegative | None = msgspec.field(name="lens_m", default=None)
    flare: Unit | None = None


type Event = Flow | Haze | Rain | Burning | Film

# --- [TAKES]


class Camera(Stated, frozen=True, kw_only=True):
    """Where a picture is taken from: the point its middle looks at, the degrees it looks up and to the right, the focal length in its own pixels and the luminance it shows as white."""

    aim: Point = msgspec.field(name="aim_m", default=(0.0, 0.0, 0.0))
    pitch: Annotated[float, msgspec.Meta(ge=-90.0, le=90.0)] = msgspec.field(name="pitch_deg", default=0.0)
    yaw: Finite = msgspec.field(name="yaw_deg", default=0.0)
    focal: Positive = msgspec.field(name="focal_px")
    white: Positive = msgspec.field(name="white_cd_m2")

    def pose(self, distance: float, /) -> tuple[Point, Point, Point, Point]:
        """The camera's right, up and back in the scene, and where it stands at a distance from the point it looks at."""
        (sine, cosine), (left, ahead) = ((math.sin(angle), math.cos(angle)) for angle in map(math.radians, (self.pitch, self.yaw)))
        right: Point = (ahead, 0.0, left)
        up: Point = (-sine * left, cosine, sine * ahead)
        back: Point = (-cosine * left, -sine, cosine * ahead)
        x, y, z = (place + distance * axis for place, axis in zip(self.aim, back, strict=True))
        return right, up, back, (x, y, z)


class Risen(Stated, frozen=True, kw_only=True):
    """The moment smoke first reaches a height above the floor."""

    height: Positive = msgspec.field(name="front_m")


class Footage(Stated, frozen=True, kw_only=True):
    """Numbered pictures that run behind the event, as `reel.%04d.exr`, from the first and with every so many."""

    pictures: Annotated[str, msgspec.Meta(pattern=r"^[^%]*%\d*d[^%]*$")]
    first: Annotated[int, msgspec.Meta(ge=0)] = 0
    every: Count = 1

    def picture(self, index: int, /) -> str:
        """The picture behind one of the clip."""
        return self.pictures % (self.first + index * self.every)


type Ground = Unit | Name | Footage


class Grade(Stated, frozen=True, kw_only=True):
    """What a colorist or a scanner did to finished light with its white at 1, in the numbers of an ASC color decision list. A power below 1 flattens and an offset lifts black."""

    slope: tuple[NonNegative, NonNegative, NonNegative] = (1.0, 1.0, 1.0)
    offset: Point = (0.0, 0.0, 0.0)
    power: tuple[Positive, Positive, Positive] = (1.0, 1.0, 1.0)
    saturation: NonNegative = 1.0


class Take(Stated, frozen=True, kw_only=True):
    """A clip of the event over each of its grounds, named by its key.

    `size` is columns and rows, and `width` the meters they span where the middle of the picture lies. A ground is a
    level of linear light with white at 1, the path of a picture or footage, and covers the frame around its middle.
    `pieces` counts the clips of each ground, every one with random draws of its own and with the next of the grounds
    where one key lists several. The clip begins at a moment of the event, in seconds or once smoke has risen to a
    height, and `slowdown` is how many times slower than life it plays. `grade` is the correction the clip is stored
    with, and `foot` counts rows at the lower edge left black, as where a reference was cut. Moments of the clip in
    `stills` are kept in linear light before either, and `shadows` counts the steps toward each light that every ray
    searches anew, 0 for light the library stores once in coarser cells.
    """

    view: View
    size: tuple[Count, Count]
    rate: Positive = msgspec.field(name="fps")
    seconds: Positive
    width: Positive | None = msgspec.field(name="width_m", default=None)
    camera: Camera | None = None
    grounds: Annotated[Mapping[str, Ground | Annotated[tuple[Ground, ...], msgspec.Meta(min_length=1)]], msgspec.Meta(min_length=1)]
    pieces: Count = 1
    begins: NonNegative | Risen = 0.0
    slowdown: Positive = 1.0
    grade: Grade | None = None
    foot: Annotated[int, msgspec.Meta(ge=0)] = msgspec.field(name="foot_px", default=0)
    stills: tuple[NonNegative, ...] = msgspec.field(name="stills_s", default=())
    shadows: Annotated[int, msgspec.Meta(ge=0, le=128)] = 0
    reference: str = ""

    @property
    def count(self) -> int:
        """Pictures of the clip."""
        return max(1, round(self.seconds * self.rate))

    @property
    def step(self) -> float:
        """Seconds of the event from one picture to the next."""
        return 1.0 / (self.rate * self.slowdown)

    def moment(self, index: int, /) -> float:
        """Seconds of the event at which a picture is taken, from the height smoke has risen to where the clip begins there."""
        return (0.0 if isinstance(self.begins, Risen) else self.begins) + index * self.step

    def behind(self, piece: int, /) -> tuple[Ground, ...]:
        """What stands behind one piece, counted from 1, under each key of the grounds."""

        def stood(held: Ground | tuple[Ground, ...], /) -> Ground:
            match held:
                case int() | float() | str() | Footage():
                    return held
                case several:
                    return several[(piece - 1) % len(several)]

        return tuple(map(stood, self.grounds.values()))

    @property
    def distance(self) -> float | None:
        """Meters from the camera to the middle of what it shows, None where the picture is the thing itself."""
        return None if self.camera is None or self.width is None else self.camera.focal * self.width / self.size[0]


class Setting(Stated, frozen=True, kw_only=True):
    """One event or look and every clip taken of it. `measured` and `estimated` tell a reader which values others measured, and `waits` names what the library cannot do yet."""

    name: Name
    medium: Medium
    event: msgspec.Raw
    takes: Annotated[Mapping[str, Take], msgspec.Meta(min_length=1)]
    waits: str = ""
    measured: Mapping[str, object] = {}
    estimated: tuple[str, ...] = ()

    @classmethod
    def read(cls, path: Path, /) -> Outcome[Self]:
        """Reads a setting, each fault naming the key at fault."""
        return RecordFile(path=path, decoder=msgspec.json.Decoder(cls)).read()

    def happening(self, path: Path, /) -> Outcome[Event]:
        """The event itself, or what it waits for."""
        decode = catch(msgspec.json.Decoder(Event).decode, exception=msgspec.DecodeError)
        return Error(Fault.of(Reason.UNMET, self.name, member=self.waits)) if self.waits else decode(self.event).map_error(partial(Fault.of, Reason.INVALID, path))
