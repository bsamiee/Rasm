"""One picture of one side with all that decides what may stand beside it: what somebody states of it, what a frame holds in its place, and how sure that is."""

from collections.abc import Callable, Iterable, Iterator
import copy
from enum import auto, StrEnum
from itertools import chain, product
import math
from pathlib import Path
import sys
from typing import Annotated, Final, Self

from expression import Ok
import msgspec

from rasm.lighting_design.rigs.emitters import Angle
from rasm.lighting_design.rigs.placement import Rig
from rasm.mahak.rubric.attributes import Attribute
from rasm.mahak.rubric.media import Medium
from rasm.mahak.views.lights import Light, sky, Standpoint, SunAngles
from rasm.mahak.views.shots import Channel, CROP, Form, Shot, SPAN, STILL, View
from rasm.records.faults import Outcome
from rasm.records.fields import Finite, NonNegative, Positive
from rasm.records.structs import FieldEnum, layered

# --- [TYPES] ----------------------------------------------------------------------------


class Side(StrEnum):
    """Whose picture a frame holds."""

    CANDIDATE = auto()
    REFERENCE = auto()


_SHAPE: Final = (Attribute.RELIEF, Attribute.SHINE)


def _near(read: "Callable[[Frame], tuple[float, ...]]", /, *, share: float = 0.0, within: float = 0.0) -> "Callable[[Frame, Frame], bool]":
    """Compares numbers of two pictures by a share of the larger or by an amount."""
    return lambda own, other: all(math.isclose(first, second, rel_tol=share, abs_tol=within) for first, second in zip(read(own), read(other), strict=False))


class Factor(FieldEnum):
    """One thing that decides how a picture looks, by the condition that states it.

    `lacks` says what a picture that leaves it open needs, and `holds` which attributes stay open with it. `asked` tells
    whether a picture of a medium has to state it, and `near` whether two that do agree in it at any scale or crop.
    """

    WIDTH = (
        "width",
        "no measured width, as `#80cm` behind a name states one",
        (Attribute.RELIEF, Attribute.VARIETY, Attribute.DETAIL),
        lambda frame, medium: medium.scaled and (not frame.shot.whole or Factor.WIDTH in frame.estimated),
        _near(lambda frame: frame.extent if frame.pitch is None else (), share=0.02),
    )
    FORM = "form", "", (), lambda *_: False, lambda own, other: own.form is other.form
    EXPOSURE = (
        "white",
        "no `card` in a captures.json that settles exposure",
        (Attribute.COLOR,),
        lambda frame, medium: medium.lit and bool(frame.shot.lights),
        _near(lambda frame: frame.white, share=0.07),
    )
    LIGHT = (
        "light",
        "no light named, as `#raking` behind a name does",
        (*_SHAPE, Attribute.LIGHT_WITHIN),
        lambda frame, medium: medium.lit and len(frame.shot.lights) > 1 and Factor.LAMPS in frame.unknown,
        lambda *_: True,
    )
    LAMPS = (
        "rig",
        "no angles of the lamps, which a `rig` in a captures.json states, or `#sun:35:60` behind a name for a sun 35 degrees high and 60 to the right of the camera",
        _SHAPE,
        lambda frame, _: not frame.rig.same_angles(frame.rig.turned(math.pi / 2.0)),
        lambda own, other: own.rig.same_angles(other.rig) and math.isclose(own.slope, other.slope, abs_tol=5.0),
    )
    STANDPOINT = "standpoint", "", (), lambda *_: False, lambda *_: True
    ELEVATION = (
        "elevation",
        "no view named or elevation of the camera stated, as `#hand` tells of one that looks straight down",
        _SHAPE,
        lambda frame, medium: medium.lit and bool(frame.shot.lights),
        _near(lambda frame: (frame.elevation,), within=2.0),
    )
    DISTANCE = "distance", "no distance of the camera", _SHAPE, lambda frame, _: frame.slanted, _near(lambda frame: (frame.distance or 0.0,), share=0.25)
    THICKNESS = (
        "thickness",
        "no thickness the light crosses, as `--thickness` states one",
        (Attribute.LIGHT_WITHIN,),
        lambda frame, _: frame.light == Light.TRANSMITTED and frame.form is Form.PANEL,
        _near(lambda frame: (frame.thickness or 0.0,), share=0.05),
    )
    BACKDROP = "backdrop", "", (), lambda *_: False, _near(lambda frame: (frame.backdrop or 0.0,), share=0.05)
    CADENCE = (
        "rate",
        "no cadence, as `--rate` states one",
        (Attribute.MOTION,),
        lambda frame, _: frame.moving,
        lambda own, other: not own.moving or abs(math.remainder(max(own.rate, other.rate), min(own.rate, other.rate))) <= 0.02 * max(own.rate, other.rate),
    )
    SPEED = "slowdown", "no word on how far motion is slowed", (Attribute.MOTION,), lambda frame, _: frame.moving, _near(lambda frame: (frame.slowdown,), share=0.05)

    lacks: str
    holds: tuple[Attribute, ...]
    asked: "Callable[[Frame, Medium], bool]"
    near: "Callable[[Frame, Frame], bool]"

    def agrees(self, own: "Frame", other: "Frame", /) -> bool:
        """Whether two pictures can stand beside each other in it, as they also can where one of them leaves it open."""
        return self in own.unknown | other.unknown or self.near(own, other)


# --- [STATEMENTS]


class Ruler(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """A known length in a picture: both its ends in pixels from the top left, and the meters between them. A coin lends the ends of its diameter, a scale bar those of its line and a scan an inch of its resolution."""

    ends: tuple[tuple[Finite, Finite], tuple[Finite, Finite]]
    meters: Positive

    def __post_init__(self) -> None:
        """Refuses a length without two ends."""
        if self.ends[0] == self.ends[1]:
            raise ValueError("both ends of a ruler lie on one pixel")


class Setup(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """What a picture is of and how it is taken, in the fields a statement shares with a frame.

    `specimen` names the piece a picture shows, which all crops of one photograph share, and `light` one of the standard
    lights or a photographed sky, empty where nobody names it. `distance` is the meters from the camera to the middle of
    the picture, none for rays without perspective, `thickness` those light crosses in the thing and `backdrop` those
    behind it at which a ruled grid stands for light to bend. `origin` is the place in the material of its top left corner.
    `estimated` names what is stated here and only guessed, which settles nothing.
    """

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
        """What a person calls it by: its view, then its light, map and setting as far as it has them."""
        return tuple(filter(None, (self.view, self.light, self.channel, self.setting)))

    @property
    def shot(self) -> Shot:
        """The shot of its view, or one that can show anything in any light."""
        return _UNNAMED if self.view is None else self.view.shot


class Conditions(Setup, frozen=True, kw_only=True, omit_defaults=True):
    """What somebody states of a picture, each field at its default where nobody does.

    `width` is the meters its columns span, or a known length in it. `rig` states the lamps and sky it stands in, `sun`
    the angles of the sun alone, and `standpoint` the place, time and heading that tell where the sun of the light `sun`
    stood. `slope` is the degrees the thing leans from level, 90 for a wall, and `elevation` those of the camera above
    its surface. `index` counts the pictures of a clip, `time` its seconds and `slowdown` how many times slower than life
    it plays. `white` is the linear Rec.709 a white surface reads that lies in the plane of the thing with its face to the
    lamps, which holds both exposure and color balance.
    """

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
        """The rig it states, or the one of its light by name, `overcast` where it names none."""
        return self.rig or Light(self.light or Light.OVERCAST).rig

    def over(self, other: Setup, /) -> Self:
        """Takes what it leaves out from another, each value with how sure that one is of it."""
        return msgspec.structs.replace(layered(self, other), estimated=self.estimated | other.estimated & self.lacking)

    @property
    def lacking(self) -> frozenset[Factor]:
        """What it states nothing of."""
        return frozenset(factor for factor in Factor if getattr(self, factor) in {None, ""})

    def across(self, columns: int, /) -> float | None:
        """Meters some columns of the picture span."""
        match self.width:
            case Ruler(ends=(first, last), meters=meters):
                return columns * meters / math.dist(first, last)
            case width:
                return width

    def lit(self, folder: Path, cache: Path, /) -> Outcome[Self]:
        """Works out its rig: the one of its sun, of the day at its standpoint in the light `sun`, or of a photographed sky by its name.

        A standard light by its name alone stays without one, as nobody says where its lamps stood. A guessed standpoint gives
        a guessed rig, and none where its clock has the sun below the horizon.

        Returns:
            The conditions, or the fault of a sun that was not up or of a name that is neither a light nor a sky.
        """
        match self:
            case Conditions(rig=Rig()) | Conditions(light="", sun=None):
                return Ok(self)
            case Conditions(sun=SunAngles(rig=rig)):
                return Ok(msgspec.structs.replace(self, light=self.light or Light.SUN, rig=rig))
            case Conditions(light=Light.SUN, standpoint=Standpoint(rig=day)) if Factor.STANDPOINT in self.estimated:
                return day.map(lambda rig: msgspec.structs.replace(self, rig=rig, estimated=self.estimated | {Factor.LAMPS})).or_else(Ok(self))
            case Conditions(light=Light.SUN, standpoint=Standpoint(rig=day)):
                return day.map(lambda rig: msgspec.structs.replace(self, rig=rig))
            case Conditions(light=name) if name in Light:
                return Ok(self)
            case _:
                return sky(self.light, folder, cache).map(lambda held: msgspec.structs.replace(self, light=held[0], rig=held[1]))


# --- [FRAMES]


class Frame(Setup, frozen=True, kw_only=True, omit_defaults=True):
    """One picture at one pixel for each pixel a judge sees, with a value for every condition.

    What nobody states has the value it usually has and is named in `unknown`: a meter across, square on, level, in overcast
    light, a white surface reading 1. A still has no `rate`, and a clip without a stated one plays a picture a second.
    `source` names the content of the file it comes from and `content` that of the picture alone. `place` counts the
    places of one thing and `crop` the crops of one picture from 1. `gain` is the light it is shown with for each of its
    own, `bounds` the part of the source it shows and `sampled` the pixels of the source its shorter side holds at most.
    """

    side: Side
    source: str = ""
    content: str = ""
    place: int = 0
    crop: int = 0
    rig: Rig = Light.OVERCAST.rig
    slope: float = 0.0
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
    columns: int
    rows: int
    sampled: int = sys.maxsize
    bounds: tuple[float, float, float, float] | None = None

    @classmethod
    def of(cls, side: Side, stated: Conditions, size: tuple[int, int], /, *, place: int = 0) -> "Frame":
        """Begins the picture of a side by its columns and rows with what is stated of it, and what its view tells where that is left out."""
        seen = stated if stated.channel is None else stated.over(Conditions(view=View.MAPS))
        held = seen.over(Conditions(form=seen.shot.form, elevation=seen.shot.elevation, slowdown=1.0))
        index, rate = held.index or 0, held.rate or float((held.index, held.time) != (None, None))
        usual = {"side": side, "place": place, "columns": size[0], "rows": size[1], "unknown": held.lacking, "index": index, "rate": rate, "time": index / (rate or 1.0)}
        known = {name: value for name in cls.__struct_fields__ if (value := getattr(held, name, None)) is not None}
        begun = msgspec.convert({**usual, **known, "width": held.across(size[0]) or 1.0, "estimated": held.estimated - held.lacking}, cls)
        return begun if stated.rig is not None else begun.under(held.lighting)

    def under(self, rig: Rig, /) -> "Frame":
        """Takes it in a light, whose first lamp stands where the thing mirrors it into the camera in a view that asks for that."""
        return copy.replace(self, rig=rig.mirrored(Angle(elevation=math.radians(self.elevation))) if self.shot.mirrored else rig)

    def at(self, index: int, time: float, rate: float, share: float, /) -> "Frame":
        """The picture of its clip once a share of it has passed, nearer and with its lamps turned as its view moves."""
        shot = self.shot
        return copy.replace(self, index=index, time=time, rate=rate, width=self.width * shot.closes**share, rig=self.rig.turned(math.radians(shot.turn * share)))

    # --- [IDENTITY]

    @property
    def moving(self) -> bool:
        """Whether the frame belongs to a clip."""
        return self.rate > 0.0

    @property
    def plain(self) -> bool:
        """Whether it is a whole still of the thing itself: no crop, no map and no moment of a clip."""
        return not self.crop and not self.moving and self.channel is None

    @property
    def identity(self) -> tuple[object, ...]:
        """What its pixels follow from: the picture it is cut out of, the part, the size and the light it is shown with."""
        return self.content, self.bounds, self.columns, self.rows, self.gain

    @property
    def uncut(self) -> tuple[object, ...]:
        """What tells the still or clip it was cut out of from the others of its side."""
        return self.view, self.light, self.channel, self.setting, self.place, self.moving

    @property
    def track(self) -> tuple[object, ...]:
        """What tells one still, crop or clip of a side from its others."""
        return *self.uncut, self.crop

    @property
    def match(self) -> str:
        """Name shared by both sides of a view, down to the crop and the moment."""
        numbered = (f"{key}{number}" for key, number in (("crop", self.crop), ("place", self.place)) if number)
        return "-".join((*self.names, *numbered, *((f"{self.time:.6f}s",) if self.moving else ())))

    @property
    def file(self) -> str:
        """Name of the picture inside its comparison."""
        return f"{'-'.join(filter(None, (self.side, self.match)))}.png"

    @property
    def amounts(self) -> tuple[str, ...]:
        """What is known of it in numbers, each with its unit."""
        slowed = None if self.slowdown == 1.0 else self.slowdown
        still = (Factor.WIDTH, self.width, "m across"), (Factor.ELEVATION, self.elevation, "° elevation"), (Factor.THICKNESS, self.thickness, "m thick")
        clip = (Factor.CADENCE, self.time, "s"), (Factor.CADENCE, self.rate, "fps"), (Factor.SPEED, slowed, "times slower than life")
        rows, frame = ((*still, *clip), (f"frame {self.index}",)) if self.moving else (still, ())
        return *(f"{number:g} {unit}" for factor, number, unit in rows if number is not None and factor not in self.unknown), *frame

    @property
    def description(self) -> str:
        """Observable viewing conditions without producer identity or attribution."""
        form, crop = "" if Factor.FORM in self.unknown else self.form, f"crop {self.crop}" if self.crop else ""
        return ", ".join(filter(None, (f"{self.columns} by {self.rows} px", self.view, self.light, form, self.channel, self.setting, *self.amounts, crop)))

    # --- [EVIDENCE]

    @property
    def attributes(self) -> frozenset[Attribute]:
        """What it can show: what its map or its view does or, square on a surface of known width, what the views from its whole down to its own pixels do.

        Without any of these it can show all but motion, which a clip alone does.
        """
        if self.channel is not None:
            return frozenset(self.channel.attributes)
        shot, finest = self.shot, self.width * min(1.0, CROP / self.columns)
        square = shot.square and self.elevation >= 75.0 and self.form is Form.PANEL and not self.moving and Factor.WIDTH not in self.unknown
        near = ((shot, shot.across or self.width), *((view.shot, view.shot.across) for view in View if view.shot.square and not view.shot.rate))
        shown = (held for held, across in near if finest / SPAN <= across <= SPAN * self.width) if square else (shot,)
        still = frozenset({Attribute.MOTION} if shot.rate and not self.moving else ())
        return frozenset(chain.from_iterable(held.attributes for held in shown)) - still

    def doubts(self, medium: Medium, beside: "Frame", /) -> Iterator[tuple[str, tuple[Attribute, ...]]]:
        """Says what of it settles nothing beside another picture, each with the attributes that stay open for it."""
        asked = tuple(factor for factor in Factor if factor.asked(self, medium))
        yield from ((factor.lacks, factor.holds) for factor in asked if factor in self.unknown)
        yield from ((f"only an estimate, so {factor.lacks}", factor.holds) for factor in asked if factor in self.estimated)
        yield from ((said, (held,)) for said, held, short in _SHORTFALLS if short(self, medium, beside))

    # --- [CAMERA]

    @property
    def extent(self) -> tuple[float, float]:
        """Meters its columns and its rows span."""
        return self.width, self.width * self.rows / self.columns

    @property
    def slanted(self) -> bool:
        """Whether its camera looks along a plane, which it sees as a trapezoid."""
        return self.form is Form.PANEL and self.elevation < 90.0

    @property
    def reach(self) -> tuple[float, float, float, float]:
        """Meters of the surface its camera sees left of the middle of the picture, beyond it, right of it and before it.

        The rays through its corners say so for a camera that looks along the plane, as far as its horizon allows, and
        an object is laid over twice the meters it spans.
        """
        across, down = (0.5 * length for length in self.extent)
        match self.form, self.distance:
            case Form.OBJECT, _:
                return (2.0 * max(across, down),) * 4
            case _, float(distance) if self.slanted:
                turn = math.radians(self.elevation)
                height, back = distance * math.sin(turn), distance * math.cos(turn)
                far, near = (height / max(height - edge * math.cos(turn), height / HORIZON) for edge in (down, -down))
                return far * across, far * (back + down * math.sin(turn)) - back, far * across, back - near * (back - down * math.sin(turn))
            case _:
                return across, down, across, down

    @property
    def beyond(self) -> int:
        """Rows from the top of a whole picture in which its camera sees the plane past its reach, or past its horizon."""
        match self.distance, self.bounds:
            case float(distance), None if self.slanted and Factor.WIDTH not in self.unknown:
                end = distance * math.tan(math.radians(self.elevation)) * (1.0 - 1.0 / HORIZON)
                return max(0, math.ceil(self.rows * (0.5 - end / self.extent[1])))
            case _:
                return 0

    @property
    def pitch(self) -> float | None:
        """Meters per pixel where its width is known and the viewing plane admits a uniform scale."""
        return None if self.slanted or self.form is Form.OBJECT or Factor.WIDTH in self.unknown else self.width / self.columns

    def position(self, x: float, y: float, /) -> tuple[float, float] | None:
        """Specimen coordinates in meters from a point measured from the top-left edge."""
        match self.pitch, self.origin:
            case float(pitch), (left, top):
                return left + x * pitch, top + y * pitch
            case _:
                return None

    # --- [PARTS]

    @property
    def resolution(self) -> int:
        """Pixels of the source its shorter side holds."""
        return min(self.columns, self.rows, self.sampled)

    @property
    def native(self) -> tuple[float, float, float, float]:
        """The part of its source it shows, the whole where none is stated."""
        return self.bounds or (0.0, 0.0, float(self.columns), float(self.rows))

    def source_pixel(self, x: int, y: int, /) -> tuple[float, float]:
        """Center of a displayed pixel in the upright source, in pixel-center coordinates."""
        left, top, width, height = self.native
        return left + (x + 0.5) * width / self.columns - 0.5, top + (y + 0.5) * height / self.rows - 0.5

    def region(self, x: int, y: int, size: int = CROP, /) -> tuple[int, int, int]:
        """Largest fitting square centered as closely as possible on the requested pixel."""
        side = min(size, self.columns, self.rows)
        return max(0, min(x - side // 2, self.columns - side)), max(0, min(y - side // 2, self.rows - side)), side

    def cut(self, region: tuple[float, float, float, float], size: tuple[int, int], /, *, crop: int = 0) -> "Frame":
        """Shows a region of the frame at a size of its own, keeping its place in the source and on the specimen."""
        (x, y, wide, high), (columns, rows) = region, size
        left, top, width, height = self.native
        dx, dy = width / self.columns, height / self.rows
        return copy.replace(
            self,
            crop=crop or self.crop,
            columns=columns,
            rows=rows,
            bounds=(left + dx * x, top + dy * y, wide * dx, high * dy),
            sampled=round(self.resolution * min(wide, high) / min(self.columns, self.rows)),
            origin=self.position(x, y),
            width=self.width * wide / self.columns,
        )


# --- [VALUES] ---------------------------------------------------------------------------

HORIZON: Final = 4.0
STANDARD: Final = tuple(Conditions(light=light) for light in Light)
_UNNAMED: Final = Shot(across=math.inf, elevation=None, form=None, lights=tuple(Light), rate=1.0)
_SHORTFALLS: Final[tuple[tuple[str, Attribute, Callable[[Frame, Medium, Frame], bool]], ...]] = (
    ("no angles of the lamps its turn starts from", Attribute.MOTION, lambda frame, *_: frame.moving and frame.shot.turn > 0.0 and Factor.LAMPS in frame.unknown),
    (f"fewer than {CROP} pixels a side", Attribute.DETAIL, lambda frame, medium, _: medium.lit and min(frame.native[2:]) < CROP),
    (
        "fewer pixels than the reference",
        Attribute.DETAIL,
        lambda frame, _, beside: frame.side is Side.CANDIDATE and beside.native[2] > 1.01 * beside.columns and max(beside.columns, beside.rows) < frame.shot.pixels[0],
    ),
    ("fewer pictures a second than the reference", Attribute.MOTION, lambda frame, _, beside: frame.side is Side.CANDIDATE and Factor.CADENCE not in frame.unknown and frame.rate < 0.98 * beside.rate),
)

# --- [OPERATIONS] -----------------------------------------------------------------------


def spanned(frames: Iterable[Frame], /) -> str:
    """Says the meters some pictures span, from the narrowest to the widest, and nothing where none states them."""
    widths = sorted(frame.width for frame in frames if Factor.WIDTH not in frame.unknown)
    return f"{' to '.join(dict.fromkeys(f'{width:.3g}' for width in (widths[0], widths[-1])))} m across" if widths else ""


def differences(own: Frame, other: Frame, /) -> tuple[str, ...]:
    """Names what keeps two pictures from standing beside each other at any scale or crop, leaving to coverage what one side states nothing of."""
    return tuple(factor.name.lower() for factor in Factor if not factor.agrees(own, other))


def taken_in(view: View, lights: Iterable[Conditions] = STANDARD, /, *, opaque: bool = False) -> tuple[Conditions, ...]:
    """The conditions a view is taken in: each of its lights that is among some, every photographed sky where it has a light, and each of its maps and settings. A flat panel of an opaque thing has none with the light behind it."""
    shot = view.shot
    closed = {Light.TRANSMITTED} if opaque and shot.form is Form.PANEL else ()
    return (
        *(copy.replace(held, view=view) for held in lights if shot.lights and held.light not in closed and (held.light in shot.lights or held.light not in Light)),
        *(Conditions(view=view, channel=channel) for channel in shot.channels),
        *(Conditions(view=view, setting=setting) for setting in shot.settings),
    )


def requested(side: Side, views: Iterable[View], lights: Iterable[Conditions] = STANDARD, /, *, thickness: float | None = None, pixels: int | None = None) -> Iterator[Frame]:
    """Lists every picture of some views in some lights, as a producer without a photograph to follow takes them, a full still at `pixels` a side where given.

    Yields:
        Frames of each view by its lights, maps and settings, then its places, then its moments.
    """
    asked = tuple(lights)
    for view in views:
        shot = view.shot
        count = max(1, round(shot.seconds * shot.rate))
        size = (pixels, pixels) if pixels is not None and shot.pixels == (STILL, STILL) else shot.pixels
        for stated, place in product(taken_in(view, asked, opaque=thickness is None), range(shot.places)):
            held = Conditions(width=shot.across or None, rate=shot.rate or None, thickness=thickness if stated.light == Light.TRANSMITTED else None)
            first = Frame.of(side, stated.over(held), size, place=place).under(stated.lighting)
            yield from (first.at(index, index * shot.seconds / count, shot.rate, index / max(count - 1, 1)) for index in range(count))
