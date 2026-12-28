"""What somebody states of a picture, and the frame that holds a value for all of it."""

from collections.abc import Iterable, Iterator
import copy
from enum import auto, StrEnum
from itertools import chain, product
import math
from pathlib import Path
import sys
from typing import Annotated, ClassVar, Final, Self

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


class Factor(FieldEnum):
    """One thing two pictures have to agree in, by the condition that states it, with what a picture needs that leaves it open and the attributes that stay open with it."""

    WIDTH = "width", "no measured width, as `#80cm` behind a name states one", (Attribute.RELIEF, Attribute.VARIETY, Attribute.DETAIL)
    FORM = "form", "", ()
    EXPOSURE = "white", "no `card` in a captures.json that settles exposure", (Attribute.COLOR,)
    LIGHT = "light", "no light named, as `#raking` behind a name does", (Attribute.RELIEF, Attribute.SHINE, Attribute.LIGHT_WITHIN)
    LAMPS = "rig", "no angles of the lamps, as a `rig` in a captures.json or `#sun:35:60` behind a name states them", (Attribute.RELIEF, Attribute.SHINE)
    STANDPOINT = "standpoint", "", ()
    ELEVATION = "elevation", "no view named or elevation of the camera stated, as `#hand` tells of one that looks straight down", (Attribute.RELIEF, Attribute.SHINE)
    DISTANCE = "distance", "no distance of the camera", (Attribute.RELIEF, Attribute.SHINE)
    THICKNESS = "thickness", "no thickness the light crosses, as `--thickness` states one", (Attribute.LIGHT_WITHIN,)
    BACKDROP = "backdrop", "", ()
    CADENCE = "rate", "no cadence, as `--rate` states one", (Attribute.MOTION,)
    SPEED = "slowdown", "no word on how far motion is slowed", (Attribute.MOTION,)

    lacks: str
    holds: tuple[Attribute, ...]


class Ruler(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """A known length in a picture: both its ends in pixels from the top left, and the meters between them."""

    ends: tuple[tuple[Finite, Finite], tuple[Finite, Finite]]
    meters: Positive

    def __post_init__(self) -> None:
        """Refuses a length without two ends."""
        if self.ends[0] == self.ends[1]:
            raise ValueError("both ends of a ruler lie on one pixel")


class Setup(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """What a statement of a picture and its frame share.

    `specimen` names the piece all crops of one photograph show, `light` a standard light or a photographed sky. `distance`
    is None for rays without perspective, `thickness` is what light crosses and `backdrop` what lies between the thing and a
    ruled grid. `origin` is its top left corner in the material. `estimated` names what is a guess.
    """

    unnamed: ClassVar[Shot] = Shot(across=math.inf, elevation=None, form=None, lights=tuple(Light), rate=1.0)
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
        """Its view, light, map and setting, as far as it has them."""
        return tuple(filter(None, (self.view, self.light, self.channel, self.setting)))

    @property
    def shot(self) -> Shot:
        """The shot of its view, or one that can show anything in any light."""
        return self.unnamed if self.view is None else self.view.shot


class Conditions(Setup, frozen=True, kw_only=True, omit_defaults=True):
    """What somebody states of a picture, each field at its default where nobody does.

    `width` is the meters its columns span. `sun` and `standpoint` tell where the sun of the light `sun` stood where no `rig`
    does. `slope` is the degrees the thing leans from level, 90 for a wall, and `elevation` those of the camera above its
    surface. `white` is the linear Rec.709 of a white card in its plane, face to the lamps, and `slowdown` how many
    times slower than life a clip plays.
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
        """Its rig, or that of its light by name, `overcast` without one."""
        return self.rig or Light(self.light or Light.OVERCAST).rig

    def over(self, other: Setup, /) -> Self:
        """Takes what it leaves out from another, guesses as guesses."""
        return msgspec.structs.replace(layered(self, other), estimated=self.estimated | other.estimated & self.lacking)

    @property
    def lacking(self) -> frozenset[Factor]:
        """What it states nothing of."""
        return frozenset(factor for factor in Factor if getattr(self, factor) in {None, ""})

    def across(self, columns: int, /) -> float | None:
        """Meters some of its columns span."""
        return columns * self.width.meters / math.dist(*self.width.ends) if isinstance(self.width, Ruler) else self.width

    def lit(self, folder: Path, cache: Path, /) -> Outcome[Self]:
        """Works out its rig from its sun, its standpoint or a photographed sky. A standard light alone gives none, as nobody says where its lamps stood.

        Returns:
            The conditions, or the fault of a sun that was not up or of a name that is neither a light nor a sky.
        """
        guess = Factor.STANDPOINT in self.estimated
        match self:
            case Conditions(rig=None, sun=SunAngles(rig=rig)):
                return Ok(msgspec.structs.replace(self, light=self.light or Light.SUN, rig=rig))
            case Conditions(rig=None, light=Light.SUN, standpoint=Standpoint(rig=day)):
                known = day.map(lambda rig: msgspec.structs.replace(self, rig=rig, estimated=self.estimated | ({Factor.LAMPS} if guess else set())))
                return known.or_else(Ok(self)) if guess else known
            case Conditions(rig=None, light=name) if name and name not in Light:
                return sky(name, folder, cache).map(lambda held: msgspec.structs.replace(self, light=held[0], rig=held[1]))
            case _:
                return Ok(self)


class Frame(Setup, frozen=True, kw_only=True, omit_defaults=True):
    """One picture at one pixel for each pixel a judge sees.

    What nobody states is in `unknown` and has its usual value: a meter across, square on, level, overcast, white at 1. A still
    has no `rate`, and a clip without a stated one plays a picture a second. `source` names the content of its file and
    `content` that of the picture. `place` counts the places of one thing, `crop` the crops of one picture from 1. `gain` is
    the light it is shown with, `bounds` its part of the source and `sampled` the most pixels of that its shorter side holds.
    """

    horizon: ClassVar[float] = 4.0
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
        """Begins a picture by its columns and rows from what is stated of it, then from its view."""
        seen = stated if stated.channel is None else stated.over(Conditions(view=View.MAPS))
        held = seen.over(Conditions(form=seen.shot.form, elevation=seen.shot.elevation, slowdown=1.0))
        index, rate = held.index or 0, held.rate or float((held.index, held.time) != (None, None))
        usual = {"side": side, "place": place, "columns": size[0], "rows": size[1], "unknown": held.lacking, "index": index, "rate": rate, "time": index / (rate or 1.0)}
        known = {name: value for name in cls.__struct_fields__ if (value := getattr(held, name, None)) is not None}
        begun = msgspec.convert({**usual, **known, "width": held.across(size[0]) or 1.0, "estimated": held.estimated - held.lacking}, cls)
        return begun if stated.rig is not None else begun.under(held.lighting)

    def under(self, rig: Rig, /) -> "Frame":
        """Takes it in a light, mirrored into the camera where its view asks for that."""
        return copy.replace(self, rig=rig.mirrored(Angle(elevation=math.radians(self.elevation))) if self.shot.mirrored else rig)

    def at(self, index: int, time: float, rate: float, share: float, /) -> "Frame":
        """The picture of its clip once a share of it has passed, moved as its view moves."""
        shot = self.shot
        return copy.replace(self, index=index, time=time, rate=rate, width=self.width * shot.closes**share, rig=self.rig.turned(math.radians(shot.turn * share)))

    @property
    def moving(self) -> bool:
        """Whether the frame belongs to a clip."""
        return self.rate > 0.0

    @property
    def plain(self) -> bool:
        """Whether it is a whole still of the thing itself."""
        return not self.crop and not self.moving and self.channel is None

    @property
    def identity(self) -> tuple[object, ...]:
        """What its pixels follow from."""
        return self.content, self.bounds, self.columns, self.rows, self.gain

    @property
    def uncut(self) -> tuple[object, ...]:
        """What tells the still or clip it is cut from apart on its side."""
        return self.view, self.light, self.channel, self.setting, self.place, self.moving

    @property
    def track(self) -> tuple[object, ...]:
        """What tells its still, crop or clip apart on its side."""
        return *self.uncut, self.crop

    @property
    def match(self) -> str:
        """Name both sides of a pair share."""
        numbered = (f"{key}{number}" for key, number in (("crop", self.crop), ("place", self.place)) if number)
        return "-".join((*self.names, *numbered, *((f"{self.time:.6f}s",) if self.moving else ())))

    @property
    def file(self) -> str:
        """Name of the picture inside its comparison."""
        return f"{'-'.join(filter(None, (self.side, self.match)))}.png"

    @property
    def amounts(self) -> tuple[str, ...]:
        """What is known of it in numbers."""
        slowed = None if self.slowdown == 1.0 else self.slowdown
        still = (Factor.WIDTH, self.width, "m across"), (Factor.ELEVATION, self.elevation, "° elevation"), (Factor.THICKNESS, self.thickness, "m thick")
        clip = (Factor.CADENCE, self.time, "s"), (Factor.CADENCE, self.rate, "fps"), (Factor.SPEED, slowed, "times slower than life")
        rows, frame = ((*still, *clip), (f"frame {self.index}",)) if self.moving else (still, ())
        return *(f"{number:g} {unit}" for factor, number, unit in rows if number is not None and factor not in self.unknown), *frame

    @property
    def description(self) -> str:
        """What a judge is told, without who made it."""
        form, crop = "" if Factor.FORM in self.unknown else self.form, f"crop {self.crop}" if self.crop else ""
        return ", ".join(filter(None, (f"{self.columns} by {self.rows} px", self.view, self.light, form, self.channel, self.setting, *self.amounts, crop)))

    @property
    def attributes(self) -> frozenset[Attribute]:
        """What it can show: what its map or view does or, square on a surface of known width, every view from its whole down to its own pixels."""
        shot, finest = self.shot, self.width * min(1.0, CROP / self.columns)
        own = tuple(Attribute) if self.view is None else self.view.attributes if self.channel is None else self.channel.attributes
        flat = shot.square and self.elevation >= 75.0 and self.form is Form.PANEL and not self.moving and Factor.WIDTH not in self.unknown
        views = tuple(view for view in View if view.shot.square and not view.shot.rate and finest / SPAN <= view.shot.across <= SPAN * self.width) if flat else ()
        shown = (*chain.from_iterable(view.attributes for view in views), *(() if flat and not shot.whole else own))
        return frozenset(shown) - ({Attribute.MOTION} if shot.rate and not self.moving else set())

    def doubts(self, medium: Medium, beside: "Frame", /) -> Iterator[tuple[str, tuple[Attribute, ...]]]:
        """Says what of it settles nothing beside another picture, with the attributes that stay open for it."""
        lit, made = medium.lit and bool(self.shot.lights), self.side is Side.CANDIDATE
        asked = {
            Factor.WIDTH: medium.scaled and (not self.shot.whole or Factor.WIDTH in self.estimated),
            Factor.EXPOSURE: lit,
            Factor.LIGHT: lit and len(self.shot.lights) > 1 and Factor.LAMPS in self.unknown,
            Factor.LAMPS: not self.rig.same_angles(self.rig.turned(math.pi / 2.0)),
            Factor.ELEVATION: lit,
            Factor.DISTANCE: self.slanted,
            Factor.THICKNESS: self.light == Light.TRANSMITTED and self.form is Form.PANEL,
            Factor.CADENCE: self.moving,
            Factor.SPEED: self.moving,
        }
        needed = tuple(factor for factor, needs in asked.items() if needs)
        yield from ((factor.lacks, factor.holds) for factor in needed if factor in self.unknown)
        yield from ((f"only an estimate, so {factor.lacks}", factor.holds) for factor in needed if factor in self.estimated)
        few = beside.native[2] > 1.01 * beside.columns and max(beside.columns, beside.rows) < self.shot.pixels[0]
        short = (
            ("no angles of the lamps its turn starts from", Attribute.MOTION, self.moving and self.shot.turn > 0.0 and Factor.LAMPS in self.unknown),
            (f"fewer than {CROP} pixels a side", Attribute.DETAIL, medium.lit and min(self.native[2:]) < CROP),
            ("fewer pixels than the reference", Attribute.DETAIL, made and few),
            ("fewer pictures a second than the reference", Attribute.MOTION, made and Factor.CADENCE not in self.unknown and self.rate < 0.98 * beside.rate),
        )
        yield from ((said, (attribute,)) for said, attribute, lacks in short if lacks)

    @property
    def extent(self) -> tuple[float, float]:
        """Meters its columns and its rows span."""
        return self.width, self.width * self.rows / self.columns

    @property
    def slanted(self) -> bool:
        """Whether its camera looks along a plane."""
        return self.form is Form.PANEL and self.elevation < 90.0

    @property
    def reach(self) -> tuple[float, float, float, float]:
        """Meters of the surface its camera sees left of its middle, beyond it, right of it and before it, as far as its horizon allows. An object is laid over twice what it spans."""
        across, down = (0.5 * length for length in self.extent)
        match self.form, self.distance:
            case Form.OBJECT, _:
                return (2.0 * max(across, down),) * 4
            case _, float(distance) if self.slanted:
                turn = math.radians(self.elevation)
                height, back = distance * math.sin(turn), distance * math.cos(turn)
                far, near = (height / max(height - edge * math.cos(turn), height / self.horizon) for edge in (down, -down))
                return far * across, far * (back + down * math.sin(turn)) - back, far * across, back - near * (back - down * math.sin(turn))
            case _:
                return across, down, across, down

    @property
    def beyond(self) -> int:
        """Rows from the top of a whole picture that lie past its reach."""
        away = self.distance if self.slanted and self.bounds is None and Factor.WIDTH not in self.unknown else None
        return 0 if away is None else max(0, math.ceil(self.rows * (0.5 - away * math.tan(math.radians(self.elevation)) * (1.0 - 1.0 / self.horizon) / self.extent[1])))

    @property
    def pitch(self) -> float | None:
        """Meters per pixel, where one scale holds all over."""
        return None if self.slanted or self.form is Form.OBJECT or Factor.WIDTH in self.unknown else self.width / self.columns

    def position(self, x: float, y: float, /) -> tuple[float, float] | None:
        """Meters in the material of a point, in pixels from the top left."""
        match self.pitch, self.origin:
            case float(pitch), (left, top):
                return left + x * pitch, top + y * pitch
            case _:
                return None

    @property
    def resolution(self) -> int:
        """Pixels of the source its shorter side holds."""
        return min(self.columns, self.rows, self.sampled)

    @property
    def native(self) -> tuple[float, float, float, float]:
        """The part of its source it shows."""
        return self.bounds or (0.0, 0.0, float(self.columns), float(self.rows))

    def source_pixel(self, x: int, y: int, /) -> tuple[float, float]:
        """Center of a pixel in the upright source, counted from pixel centers."""
        left, top, width, height = self.native
        return left + (x + 0.5) * width / self.columns - 0.5, top + (y + 0.5) * height / self.rows - 0.5

    def region(self, x: int, y: int, size: int = CROP, /) -> tuple[int, int, int]:
        """Left, top and side of the largest square that fits around a pixel."""
        side = min(size, self.columns, self.rows)
        return max(0, min(x - side // 2, self.columns - side)), max(0, min(y - side // 2, self.rows - side)), side

    def cut(self, region: tuple[float, float, float, float], size: tuple[int, int], /, *, crop: int = 0) -> "Frame":
        """Shows a region at a size of its own."""
        (x, y, wide, high), (columns, rows), (left, top, width, height) = region, size, self.native
        dx, dy = width / self.columns, height / self.rows
        bounds, sampled = (left + dx * x, top + dy * y, wide * dx, high * dy), round(self.resolution * min(wide, high) / min(self.columns, self.rows))
        return copy.replace(self, crop=crop or self.crop, columns=columns, rows=rows, bounds=bounds, sampled=sampled, origin=self.position(x, y), width=self.width * wide / self.columns)


# --- [VALUES] ---------------------------------------------------------------------------

STANDARD: Final = tuple(Conditions(light=light) for light in Light)

# --- [OPERATIONS] -----------------------------------------------------------------------


def spanned(frames: Iterable[Frame], /) -> str:
    """Says the meters some pictures span, nothing where none states them."""
    widths = sorted(frame.width for frame in frames if Factor.WIDTH not in frame.unknown)
    return f"{' to '.join(dict.fromkeys(f'{width:.3g}' for width in (widths[0], widths[-1])))} m across" if widths else ""


def differences(own: Frame, other: Frame, /) -> tuple[str, ...]:
    """Names what keeps two pictures from standing beside each other at any scale or crop, where both sides state it."""
    slower, faster = sorted((own.rate, other.rate))
    agreed = {
        Factor.WIDTH: bool(own.pitch or other.pitch) or all(math.isclose(first, second, rel_tol=0.02) for first, second in zip(own.extent, other.extent, strict=True)),
        Factor.FORM: own.form is other.form,
        Factor.EXPOSURE: all(math.isclose(first, second, rel_tol=0.07) for first, second in zip(own.white, other.white, strict=True)),
        Factor.LAMPS: own.rig.same_angles(other.rig) and math.isclose(own.slope, other.slope, abs_tol=5.0),
        Factor.ELEVATION: math.isclose(own.elevation, other.elevation, abs_tol=2.0),
        Factor.DISTANCE: math.isclose(own.distance or 0.0, other.distance or 0.0, rel_tol=0.25),
        Factor.THICKNESS: math.isclose(own.thickness or 0.0, other.thickness or 0.0, rel_tol=0.05),
        Factor.BACKDROP: math.isclose(own.backdrop or 0.0, other.backdrop or 0.0, rel_tol=0.05),
        Factor.CADENCE: not slower or abs(math.remainder(faster, slower)) <= 0.02 * faster,
        Factor.SPEED: math.isclose(own.slowdown, other.slowdown, rel_tol=0.05),
    }
    return tuple(factor.name.lower() for factor, agrees in agreed.items() if not agrees and factor not in own.unknown | other.unknown)


def taken_in(view: View, lights: Iterable[Conditions] = STANDARD, /, *, opaque: bool = False) -> tuple[Conditions, ...]:
    """The conditions of a view: its lights among some and every photographed sky, its maps and its settings. An opaque panel has no light behind it."""
    shot = view.shot
    closed = {Light.TRANSMITTED} if opaque and shot.form is Form.PANEL else ()
    return (
        *(copy.replace(held, view=view) for held in lights if shot.lights and held.light not in closed and (held.light in shot.lights or held.light not in Light)),
        *(Conditions(view=view, channel=channel) for channel in shot.channels),
        *(Conditions(view=view, setting=setting) for setting in shot.settings),
    )


def requested(side: Side, views: Iterable[View], lights: Iterable[Conditions] = STANDARD, /, *, thickness: float | None = None, pixels: int | None = None) -> Iterator[Frame]:
    """Lists every picture of some views in some lights, as a producer without a photograph to follow takes them, a full still at `pixels` a side.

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
