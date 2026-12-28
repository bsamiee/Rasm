"""What somebody states of a picture, and the frame that holds a value for all of it."""

from collections.abc import Iterable, Iterator
import copy
from enum import auto, StrEnum
from itertools import product
import math
from pathlib import Path
import sys
from typing import Annotated, ClassVar, Final, Self

from expression import Ok
import msgspec

from rasm.lighting_design.rigs.emitters import Angle
from rasm.lighting_design.rigs.placement import Rig
from rasm.lighting_design.rigs.skies import PhotographedSky
from rasm.mahak.rubric.attributes import Attribute
from rasm.mahak.rubric.media import Medium
from rasm.mahak.views.lights import copied, Light, sky, Standpoint, SunAngles
from rasm.mahak.views.shots import Channel, CROP, Form, Shot, SPAN, STILL, View, WHOLE
from rasm.records.faults import Outcome
from rasm.records.fields import Finite, NonNegative, Positive
from rasm.records.structs import FieldEnum, layered

# --- [TYPES] ----------------------------------------------------------------------------


class Side(StrEnum):
    """Whose picture a frame holds."""

    CANDIDATE = auto()
    REFERENCE = auto()


class Factor(FieldEnum):
    """One thing two pictures have to agree in, by the condition that states it: what a picture that leaves it open lacks, and what stays open with it."""

    WIDTH = "width", "no measured width, as `#80cm` behind a name states one", (Attribute.RELIEF, Attribute.VARIETY, Attribute.DETAIL)
    FORM = "form", "", ()
    EXPOSURE = "white", "no `card` in a captures.json that settles exposure", (Attribute.COLOR,)
    LIGHT = "light", "no light named, as `#raking` behind a name does", (Attribute.RELIEF, Attribute.SHINE, Attribute.LIGHT_WITHIN)
    LAMPS = "rig", "no angles of the lamps, as a `rig` in a captures.json, `#sun:35:60` or `#kloofendal_43d_clear:60` behind a name states them", (Attribute.RELIEF, Attribute.SHINE)
    ELEVATION = "elevation", "no view named or elevation of the camera stated, as `#hand` tells of one that looks straight down", (Attribute.RELIEF, Attribute.SHINE)
    DISTANCE = "distance", "no distance of the camera", (Attribute.RELIEF, Attribute.SHINE)
    THICKNESS = "thickness", "no thickness the light crosses, as `--thickness` states one", (Attribute.LIGHT_WITHIN,)
    BACKDROP = "backdrop", "", ()
    CADENCE = "rate", "no cadence, as `--rate` states one", (Attribute.MOTION,)
    SPEED = "slowdown", "no word on how far motion is slowed", (Attribute.MOTION,)

    lacks: str
    holds: tuple[Attribute, ...]


class Ruler(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """A known length between two pixels of a picture, counted from the top left."""

    ends: tuple[tuple[Finite, Finite], tuple[Finite, Finite]]
    meters: Positive

    def __post_init__(self) -> None:
        """Refuses a length without two ends."""
        if self.ends[0] == self.ends[1]:
            raise ValueError("both ends of a ruler lie on one pixel")


class Setup(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """What a statement of a picture and its frame share.

    `specimen` names the piece it shows, `light` a standard light or a photographed sky. `distance` is None for rays without
    perspective, `thickness` what light crosses and `backdrop` how far behind a ruled grid hangs. `origin` is its top left corner
    in the material, and `estimated` names guesses.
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
        """The shot of its map or view, or one that can show anything in any light."""
        match self.channel, self.view:
            case Channel(), _:
                return View.MAPS.shot
            case None, View(shot=shot):
                return shot
            case _:
                return self.unnamed


class Conditions(Setup, frozen=True, kw_only=True, omit_defaults=True):
    """What somebody states of a picture.

    `width` is the meters its columns span, `slope` the degrees the thing leans from level, `elevation` those of the camera above
    its surface, `white` the linear Rec.709 of a white card in its plane and `slowdown` how many times slower than life a clip
    plays. `sun` and `standpoint` tell where the sun stood where no `rig` does.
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

    @property
    def lacking(self) -> frozenset[Factor]:
        """What it states nothing of."""
        return frozenset(factor for factor in Factor if getattr(self, factor) in {None, ""})

    def over(self, other: Setup, /) -> Self:
        """Takes what it leaves out from another, guesses as guesses."""
        return msgspec.structs.replace(layered(self, other), estimated=self.estimated | other.estimated & self.lacking)

    def across(self, columns: int, /) -> float | None:
        """Meters some of its columns span."""
        return columns * self.width.meters / math.dist(*self.width.ends) if isinstance(self.width, Ruler) else self.width

    def lit(self, folder: Path, cache: Path, /) -> Outcome[Self]:
        """Works out its rig from a sun, a standpoint or a photographed sky, a guess where a compass or nobody tells the side. A light by name gives none, as nobody says where its lamps stood.

        Returns:
            The conditions, or the fault of a sun below the horizon or of a name that is no light.
        """

        def under(light: str, rig: Rig, /, *, guess: bool = False) -> Self:
            return msgspec.structs.replace(self, light=light, rig=rig, estimated=self.estimated | ({Factor.LAMPS} if guess else set()))

        match self:
            case Conditions(rig=Rig(sky=PhotographedSky(file=file) as shown) as rig) if (folder / file).is_file():
                return copied(folder / file, cache).map(lambda name: under(self.light, msgspec.structs.replace(rig, sky=msgspec.structs.replace(shown, file=name))))
            case Conditions(rig=None, sun=SunAngles(rig=rig)):
                return Ok(under(self.light or Light.SUN, rig))
            case Conditions(rig=None, light=Light.SUN, standpoint=Standpoint(estimated=guess, rig=day)) | Conditions(rig=None, light="", standpoint=Standpoint(estimated=False as guess, rig=day)):
                return day.map(lambda rig: under(Light.SUN, rig, guess=guess))
            case Conditions(rig=None, light=name) if name and name not in Light:
                return sky(name, folder, cache).map(lambda held: under(held[0], held[1], guess=held[2]))
            case _:
                return Ok(self)


class Frame(Setup, frozen=True, kw_only=True, omit_defaults=True):
    """One picture at one pixel for each pixel a judge sees.

    What nobody states is in `unknown` and has its usual value. A still has no `rate`, and a clip of unknown cadence plays a
    picture a second. `source` names the content of its file, `content` its own. `place` counts the places of one thing and
    `crop` the crops of one picture from 1. It is shown with `gain` times its light and, in black and white, by the linear
    Rec.709 of a `gray` of luminance 1. `bounds` is its part of the source, and `sampled` the most pixels of that its shorter
    side holds.
    """

    horizon: ClassVar[float] = 4.0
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
    def of(cls, side: Side, stated: Conditions, size: tuple[int, int], /, *, place: int = 0) -> "Frame":
        """Begins a picture by its columns and rows from what is stated of it, then from its view. A number or a time makes it one of a clip."""
        held = stated.over(Conditions(form=stated.shot.form, elevation=stated.shot.elevation, slowdown=1.0))
        cadence, moving = held.rate or 1.0, (held.index, held.time) != (None, None)
        moment = {"index": round((held.time or 0.0) * cadence), "time": (held.index or 0) / cadence}
        usual = {"side": side, "place": place, "columns": size[0], "rows": size[1], "unknown": held.lacking, **moment}
        known = {name: value for name in cls.__struct_fields__ if (value := getattr(held, name, None)) is not None}
        settled = {"rate": cadence * moving, "width": held.across(size[0]) or 1.0, "estimated": held.estimated - held.lacking}
        begun = msgspec.convert({**usual, **known, **settled}, cls)
        return begun if stated.rig is not None else begun.under(held.lighting)

    def under(self, rig: Rig, /) -> "Frame":
        """Takes it in a light, mirrored into the camera where its view asks for that."""
        return copy.replace(self, rig=rig.mirrored(Angle(elevation=math.radians(self.elevation))) if self.shot.mirrored else rig)

    def beside(self, other: "Frame", /) -> "Frame":
        """Leaves open and guesses in it what another one does, to say what is known of both."""
        return copy.replace(self, unknown=self.unknown | other.unknown, estimated=self.estimated | other.estimated)

    @property
    def size(self) -> tuple[int, int]:
        """Its columns and rows."""
        return self.columns, self.rows

    @property
    def moving(self) -> bool:
        """Whether the frame belongs to a clip."""
        return self.rate > 0.0

    @property
    def plain(self) -> bool:
        """Whether it is a whole still of the thing itself."""
        return self.channel is None and not (self.crop or self.moving)

    @property
    def identity(self) -> tuple[object, ...]:
        """What its pixels follow from."""
        return self.content, self.bounds, *self.size, self.gain, self.gray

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
        numbered = (f"crop{self.crop}", self.crop), (f"place{self.place}", self.place), (f"{self.time:.6f}s", self.moving)
        return "-".join((*self.names, *(name for name, counts in numbered if counts)))

    @property
    def file(self) -> str:
        """Name of the picture inside its comparison."""
        return f"{'-'.join(filter(None, (self.side, self.match)))}.png"

    @property
    def unsure(self) -> frozenset[Factor]:
        """What has a usual value or a guess for its own."""
        return self.unknown | self.estimated

    @property
    def description(self) -> str:
        """What is known of it, without who made it or the name of a photographed sky, which can be that of a person's file."""
        light = self.light if self.light in {"", *Light} else "photographed sky"
        named = (self.view or "", None), (light, Factor.LIGHT), (self.form, Factor.FORM), (self.channel or "", None), (self.setting, None)
        still = (f"{self.width:.3g} m across", Factor.WIDTH), (f"{self.elevation:.3g}° elevation", Factor.ELEVATION), (f"{self.thickness or 0.0:.3g} m thick", Factor.THICKNESS)
        slowed = "" if self.slowdown == 1.0 else f"{self.slowdown:.3g} times slower than life"
        clip = ((f"{self.time:g} s", Factor.CADENCE), (f"{self.rate:g} fps", Factor.CADENCE), (slowed, Factor.SPEED), (f"frame {self.index}", None)) if self.moving else ()
        shown = ("in black and white" if self.gray else "", None), (f"crop {self.crop}" if self.crop else "", None)
        known = (text for text, factor in (*named, *still, *clip, *shown) if text and factor not in self.unsure)
        return ", ".join((f"{self.columns} by {self.rows} px", *known))

    @property
    def attributes(self) -> frozenset[Attribute]:
        """What its map or view can show or, square on a surface of known width, every view from its whole down to its own pixels."""
        shot, named, finest = self.shot, self.channel or self.view, self.width * min(1.0, CROP / self.columns)
        own = frozenset(Attribute if named is None else named.attributes)
        flat = shot.square and self.elevation >= 75.0 and self.form is Form.PANEL and not self.moving and Factor.WIDTH not in self.unknown
        near = (view.attributes for view in View if view.shot.square and not view.shot.rate and finest / SPAN <= view.shot.across <= SPAN * self.width)
        shown = frozenset(own if shot.whole else ()).union(*near) if flat else own
        lost = (Attribute.MOTION, shot.rate > 0.0 and not self.moving), (Attribute.COLOR, self.gray is not None)
        return shown.difference(attribute for attribute, gone in lost if gone)

    def doubts(self, medium: Medium, beside: "Frame", /) -> Iterator[tuple[str, tuple[Attribute, ...]]]:
        """Says what of it settles nothing beside another picture, with what stays open for it."""
        shot, lit, made = self.shot, medium.lit and bool(self.shot.lights), self.side is Side.CANDIDATE
        asked = {
            Factor.WIDTH: medium.scaled and (not shot.whole or Factor.WIDTH in self.estimated),
            Factor.EXPOSURE: lit,
            Factor.LIGHT: lit and len(shot.lights) > 1 and Factor.LAMPS in self.unknown,
            Factor.LAMPS: not self.rig.same_angles(self.rig.turned(math.pi / 2.0)),
            Factor.ELEVATION: lit,
            Factor.DISTANCE: self.slanted,
            Factor.THICKNESS: self.light == Light.TRANSMITTED and self.form is Form.PANEL,
            Factor.CADENCE: self.moving,
            Factor.SPEED: self.moving,
        }
        open_to = (self.unknown, ""), (self.estimated - self.unknown, "only an estimate, so ")
        few = beside.reduction > 1.01 and max(beside.size) < shot.pixels[0]
        slow = Factor.CADENCE not in self.unknown | beside.unknown and self.rate < 0.98 * beside.rate
        rows = (
            *((needed and factor in held, f"{said}{factor.lacks}", factor.holds) for held, said in open_to for factor, needed in asked.items()),
            (self.moving and shot.turn > 0.0 and Factor.LAMPS in self.unknown, "no angles of the lamps its turn starts from", (Attribute.MOTION,)),
            (medium.lit and min(self.native[2:]) < CROP, f"fewer than {CROP} pixels a side", (Attribute.DETAIL,)),
            (made and few, "fewer pixels than the reference", (Attribute.DETAIL,)),
            (made and slow, "fewer pictures a second than the reference", (Attribute.MOTION,)),
        )
        return ((said, holds) for applies, said, holds in rows if applies)

    def differences(self, other: "Frame", /) -> tuple[str, ...]:
        """Names what keeps it apart from another picture at any scale or crop, where both state it. A backdrop nobody states is none."""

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
        """Meters its columns and its rows span."""
        return self.width, self.width * self.rows / self.columns

    @property
    def slanted(self) -> bool:
        """Whether its camera looks along a plane."""
        return self.form is Form.PANEL and self.elevation < 90.0

    @property
    def skyline(self) -> float:
        """Meters above its middle at which a slanted camera looks over the horizon of its picture, without an end for any other."""
        return math.inf if self.distance is None or not self.slanted else self.distance * math.tan(math.radians(self.elevation)) * (1.0 - 1.0 / self.horizon)

    @property
    def reach(self) -> tuple[float, float, float, float]:
        """Meters of the surface its camera sees left of its middle, beyond, right of and before it, as far as its horizon allows. An object is laid over twice what it spans."""
        across, down = (0.5 * length for length in self.extent)
        match self.form, self.distance:
            case Form.OBJECT, _:
                every = 2.0 * max(across, down)
                return every, every, every, every
            case _, float(distance) if self.slanted:
                turn = math.radians(self.elevation)
                height, back = distance * math.sin(turn), distance * math.cos(turn)
                top = min(down, self.skyline)
                far, near = (height / (height - edge * math.cos(turn)) for edge in (top, -down))
                return far * across, far * (back + top * math.sin(turn)) - back, far * across, back - near * (back - down * math.sin(turn))
            case _:
                return across, down, across, down

    @property
    def beyond(self) -> int:
        """Rows from the top of a whole picture that lie past its reach."""
        seen = self.skyline if self.bounds is None and Factor.WIDTH not in self.unknown else math.inf
        return max(0, math.ceil(self.rows * max(0.5 - seen / self.extent[1], 0.0)))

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
        return min(*self.size, self.sampled)

    @property
    def native(self) -> tuple[float, float, float, float]:
        """The part of its source it shows."""
        return self.bounds or (0.0, 0.0, float(self.columns), float(self.rows))

    @property
    def reduction(self) -> float:
        """Pixels of its source across one of its own."""
        return self.native[2] / self.columns

    def source_pixel(self, x: int, y: int, /) -> tuple[float, float]:
        """Center of a pixel in the upright source, counted from pixel centers."""
        left, top, width, height = self.native
        return left + (x + 0.5) * width / self.columns - 0.5, top + (y + 0.5) * height / self.rows - 0.5

    def seen_in(self, other: "Frame", x: int, y: int, /) -> tuple[int, int]:
        """The pixel of another cut of its source that shows one of its own, at the nearest edge where that shows another part."""
        (left, top, width, height), (across, down) = other.native, self.source_pixel(x, y)
        column, row = (across + 0.5 - left) * other.columns / width, (down + 0.5 - top) * other.rows / height
        return min(max(int(column), 0), other.columns - 1), min(max(int(row), 0), other.rows - 1)

    def cut(self, region: tuple[float, float, float, float], size: tuple[int, int], /, *, crop: int = 0) -> "Frame":
        """Shows a region at a size of its own."""
        (x, y, wide, high), (columns, rows), (left, top, width, height) = region, size, self.native
        dx, dy = width / self.columns, height / self.rows
        bounds, sampled = (left + dx * x, top + dy * y, wide * dx, high * dy), round(self.resolution * min(wide, high) / min(self.size))
        return copy.replace(self, crop=crop or self.crop, columns=columns, rows=rows, bounds=bounds, sampled=sampled, origin=self.position(x, y), width=self.width * wide / self.columns)

    def reduced(self, share: float, /) -> "Frame":
        """The whole of it averaged down to a share of its size, never enlarged."""
        columns, rows = (max(1, round(count * min(1.0, share))) for count in self.size)
        return self.cut((0.0, 0.0, *self.size), (columns, rows))

    @property
    def fitted(self) -> "Frame":
        """The whole of it at the longest edge every judge takes whole, so no client reduces it out of sight."""
        return self.reduced(WHOLE / max(self.size))

    def around(self, x: int, y: int, size: int = CROP, /) -> "Frame":
        """The largest square of a size that fits around a pixel, at full size as far as a judge takes it whole."""
        side = min(size, *self.size)
        left, top = (max(0, min(at - side // 2, count - side)) for at, count in zip((x, y), self.size, strict=True))
        return self.cut((left, top, side, side), (side, side)).fitted


# --- [VALUES] ---------------------------------------------------------------------------

STANDARD: Final = tuple(Conditions(light=light) for light in Light)

# --- [OPERATIONS] -----------------------------------------------------------------------


def spanned(frames: Iterable[Frame], /) -> str:
    """Says the meters some pictures span, nothing where none states them."""
    match sorted(frame.width for frame in frames if Factor.WIDTH not in frame.unknown):
        case [least, *_] as widths:
            return f"{' to '.join(dict.fromkeys(f'{width:.3g}' for width in (least, widths[-1])))} m across"
        case _:
            return ""


def taken_in(view: View, lights: tuple[Conditions, ...] = STANDARD, /, *, opaque: bool = False) -> tuple[Conditions, ...]:
    """The conditions of a view: its lights among some with every photographed sky, its maps and settings. An opaque panel has no light behind it."""
    shot = view.shot
    refused = frozenset(Light).difference(shot.lights).union((Light.TRANSMITTED,) if opaque and shot.form is Form.PANEL else ())
    return (
        *(copy.replace(held, view=view) for held in lights if shot.lights and held.light not in refused),
        *(Conditions(view=view, channel=channel) for channel in shot.channels),
        *(Conditions(view=view, setting=setting) for setting in shot.settings),
    )


def requested(side: Side, views: Iterable[View], lights: tuple[Conditions, ...] = STANDARD, /, *, thickness: float | None = None, pixels: int | None = None) -> Iterator[Frame]:
    """Lists the pictures of some views as a producer without a photograph to follow takes them, a full still at `pixels` a side.

    Yields:
        Frames of each view by its conditions, then its places, then its moments.
    """
    for view in views:
        shot = view.shot
        count, size = max(1, round(shot.seconds * shot.rate)), (pixels, pixels) if pixels is not None and shot.pixels == (STILL, STILL) else shot.pixels
        for stated, place in product(taken_in(view, lights, opaque=thickness is None), range(shot.places)):
            held = Conditions(width=shot.across or None, rate=shot.rate or None, thickness=thickness if stated.light == Light.TRANSMITTED else None)
            first = Frame.of(side, stated.over(held), size, place=place).under(stated.lighting)
            yield from (copy.replace(first, index=index, time=index * shot.seconds / count, rate=shot.rate) for index in range(count))
