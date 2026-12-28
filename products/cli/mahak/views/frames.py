"""One picture of one side with all that decides what may stand beside it: its scale, camera, light, thickness, exposure and place in its source."""

from collections.abc import Callable, Iterable, Iterator
import copy
from enum import auto, StrEnum
import math
from typing import Annotated, Final

import msgspec

from rasm.mahak.rubric.attributes import Attribute
from rasm.mahak.rubric.media import Medium
from rasm.mahak.views.lights import Light, Rig
from rasm.mahak.views.shots import Conditions, CROP, Form, Scale, SPAN, STILL, taken_in, View
from rasm.records.fields import Unit

# --- [TYPES] ----------------------------------------------------------------------------


class Side(StrEnum):
    """Whose picture a frame holds."""

    CANDIDATE = auto()
    REFERENCE = auto()


class Card(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True, forbid_unknown_fields=True):
    """A patch of known reflectance in a picture, by its left, top, width and height in pixels, in a `file` of its own where it was taken apart in the same light."""

    bounds: tuple[int, int, Annotated[int, msgspec.Meta(ge=1)], Annotated[int, msgspec.Meta(ge=1)]]
    reflectance: Unit = 0.18
    file: str = ""


HORIZON: Final = 4.0


class Frame(Conditions, frozen=True, kw_only=True):
    """One picture at one pixel for each pixel a judge sees.

    `source` names the content of the file it comes from and `content` that of the picture alone. `place` counts the
    places of one thing and `crop` the crops of one picture from 1. `backdrop` is the meters behind the thing at which
    a ruled grid stands for light to bend. `gain` is the light it is shown with for each of its own, `bounds` the part
    of the source it shows and `sampled` the pixels of the source its shorter side holds where they are fewer than its own.
    """

    side: Side
    source: str = ""
    content: str = ""
    place: int = 0
    crop: int = 0
    backdrop: float | None = None
    gain: float = 1.0
    columns: int = 0
    rows: int = 0
    sampled: int | None = None
    bounds: tuple[float, float, float, float] | None = None

    @classmethod
    def of(cls, side: Side, stated: Conditions, /, *, place: int = 0) -> "Frame":
        """Begins the picture of a side with what is stated of it, and the form and elevation of its view where those are left out."""
        shot = stated.shot
        held = {name: getattr(stated, name) for name in Conditions.__struct_fields__}
        elevation = shot.elevation if stated.elevation is None else stated.elevation
        return msgspec.convert({**held, "side": side, "place": place, "form": stated.form or shot.form, "elevation": elevation}, cls)

    # --- [IDENTITY]

    @property
    def moving(self) -> bool:
        """Whether the frame belongs to a clip, including sequences with no stated rate."""
        return self.time is not None or self.index is not None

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
    def attributes(self) -> frozenset[Attribute]:
        """What it can show: what its map or its view does or, square on a surface of known width, what the views from its whole down to its own pixels do.

        Without any of these it can show all but motion, which a clip alone does.
        """
        if self.channel is not None:
            return frozenset(self.channel.attributes)
        shot, finest = self.shot, (self.width or 0.0) * min(1.0, CROP / max(self.columns, 1))
        square = self.form is not Form.OBJECT and not self.moving and (self.elevation is None or self.elevation >= 75.0) and (self.view is None or shot.square)
        near = (held for view in View if (held := view.shot).square and held.rate is None and held.across is not None and finest / SPAN <= held.across <= SPAN * (self.width or 0.0))
        shown = (*((shot,) if self.view is not None and shot.across is None else ()), *near) if square and self.width is not None else (shot,)
        still = not self.moving and (self.view is None or shot.rate is not None)
        return frozenset(attribute for held in shown for attribute in held.attributes if not (still and attribute is Attribute.MOTION))

    @property
    def match(self) -> str:
        """Name shared by both sides of a view, down to the crop and the moment."""
        numbered = (f"{key}{number}" for key, number in (("crop", self.crop), ("place", self.place)) if number)
        moment = (f"frame{self.index}",) if self.index is not None else (f"{self.time:.6f}s",) if self.time is not None else ()
        return "-".join((*self.names, *numbered, *moment))

    @property
    def file(self) -> str:
        """Name of the picture inside its comparison."""
        return f"{'-'.join(filter(None, (self.side, self.match)))}.png"

    @property
    def description(self) -> str:
        """Observable viewing conditions without producer identity or attribution."""
        crop = f"crop {self.crop}" if self.crop else ""
        return ", ".join(filter(None, (f"{self.columns} by {self.rows} px", self.view, self.light, self.form, self.channel, self.setting, *self.amounts, crop)))

    # --- [CAMERA]

    @property
    def lighting(self) -> Rig | None:
        """The lamps and sky it was taken in, those of its light in its view unless stated."""
        height = self.shot.elevation if self.elevation is None else self.elevation
        match self.rig, self.light:
            case None, Light(rig=rig):
                return rig.mirrored(height) if self.shot.mirrored and height is not None else rig
            case rig, _:
                return rig

    @property
    def extent(self) -> tuple[float, float] | None:
        """Meters its columns and its rows span."""
        return None if self.width is None else (self.width, self.width * self.rows / self.columns)

    @property
    def slanted(self) -> bool:
        """Whether its camera looks along a plane, which it sees as a trapezoid."""
        return self.form is not Form.OBJECT and self.elevation is not None and self.elevation < 90.0

    @property
    def reach(self) -> tuple[float, float, float, float]:
        """Meters of the surface its camera sees left of the middle of the picture, beyond it, right of it and before it.

        The rays through its corners say so for a camera that looks along the plane, as far as its horizon allows, and
        an object is laid over twice the meters it spans.
        """
        across, down = (0.5 * length for length in self.extent or (0.0, 0.0))
        match self.distance:
            case float(distance) if self.slanted:
                turn = math.radians(self.elevation or 90.0)
                height, back = distance * math.sin(turn), distance * math.cos(turn)
                far, near = (height / max(height - edge * math.cos(turn), height / HORIZON) for edge in (down, -down))
                return far * across, far * (back + down * math.sin(turn)) - back, far * across, back - near * (back - down * math.sin(turn))
            case _ if self.form is Form.OBJECT:
                span = 2.0 * max(across, down)
                return span, span, span, span
            case _:
                return across, down, across, down

    @property
    def beyond(self) -> int:
        """Rows from the top of a whole picture in which its camera sees the plane past its reach, or past its horizon."""
        match self.extent, self.distance, self.bounds:
            case (_, down), float(distance), None if self.slanted:
                end = distance * math.tan(math.radians(self.elevation or 90.0)) * (1.0 - 1.0 / HORIZON)
                return max(0, math.ceil(self.rows * (0.5 - end / down)))
            case _:
                return 0

    @property
    def pitch(self) -> float | None:
        """Meters per pixel where the viewing plane admits a uniform scale."""
        return self.width / self.columns if self.width is not None and not self.slanted and self.form is not Form.OBJECT else None

    def position(self, x: float, y: float, /) -> tuple[float, float] | None:
        """Specimen coordinates in meters from a point measured from the top-left edge."""
        pitch = self.pitch
        return (self.origin[0] + x * pitch, self.origin[1] + y * pitch) if pitch is not None and self.origin is not None else None

    # --- [PARTS]

    @property
    def resolution(self) -> int:
        """Pixels of the source its shorter side holds."""
        return min(self.columns, self.rows, *(() if self.sampled is None else (self.sampled,)))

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
            width=self.width * wide / self.columns if self.width is not None else None,
        )


class Condition(msgspec.Struct, frozen=True):
    """One thing that decides how a picture looks: its name, the attributes it holds back, what a picture that leaves it open is said to lack, when one does in a medium beside another, and when two agree in it at any scale or crop."""

    name: str
    holds: tuple[Attribute, ...] = ()
    lacks: str = ""
    open: Callable[[Frame, Medium, Frame], bool] = lambda *_: False
    agrees: Callable[[Frame, Frame], bool] = lambda *_: True

    def doubts(self, frame: Frame, medium: Medium, beside: Frame, /) -> Iterator[str]:
        """Says what a picture beside another lacks of it, or that what it states is a guess."""
        if self.open(frame, medium, beside):
            yield self.lacks
        elif self.name in frame.estimated:
            yield f"only an estimate of the {self.name}"

    @staticmethod
    def near(read: Callable[[Frame], tuple[float | None, ...] | None], /, *, share: float = 0.0, within: float = 0.0) -> Callable[[Frame, Frame], bool]:
        """Compares numbers of two pictures by a share of the larger or by an amount, apart from those either does not state."""
        return lambda own, other: all(
            first is None or second is None or math.isclose(first, second, rel_tol=share, abs_tol=within) for first, second in zip(read(own) or (), read(other) or (), strict=False)
        )


# --- [VALUES] ---------------------------------------------------------------------------

_SHAPE: Final = (Attribute.RELIEF, Attribute.SHINE)

CONDITIONS: Final = (
    Condition(
        "scale",
        (Attribute.RELIEF, Attribute.VARIETY, Attribute.DETAIL),
        "no measured width, as `#80cm` behind a name states one",
        lambda frame, medium, _: medium.scaled and (frame.scale is not Scale.STATED if frame.width is not None else not frame.shot.whole),
        Condition.near(lambda frame: frame.extent if frame.pitch is None else None, share=0.02),
    ),
    Condition("form", agrees=lambda own, other: None in {own.form, other.form} or own.form is other.form),
    Condition(
        "exposure",
        (Attribute.COLOR,),
        "no `card` in a captures.json that settles exposure",
        lambda frame, medium, _: frame.white is None and _lights(frame, medium) > 0,
        Condition.near(lambda frame: frame.white, share=0.07),
    ),
    Condition(
        "light",
        (*_SHAPE, Attribute.LIGHT_WITHIN),
        "no light named, as `#raking` behind a name does",
        lambda frame, medium, _: frame.light is None and frame.rig is None and _lights(frame, medium) > 1,
        lambda own, other: own.rig is None or other.rig is None or own.rig.alike(other.rig),
    ),
    Condition("lamps", _SHAPE, "no angles of the lamps, which a `rig` in a captures.json states", lambda frame, *_: frame.light in {Light.SUN, Light.STUDIO, Light.RAKING} and frame.rig is None),
    Condition("path", (Attribute.MOTION,), "no angles of the lamps its turn starts from", lambda frame, *_: frame.moving and frame.shot.turn > 0.0 and frame.rig is None),
    Condition(
        "elevation",
        _SHAPE,
        "no view named or elevation of the camera stated, as `#hand` tells of one that looks straight down",
        lambda frame, medium, _: frame.elevation is None and _lights(frame, medium) > 0,
        Condition.near(lambda frame: (frame.elevation,), within=2.0),
    ),
    Condition("distance", _SHAPE, "no distance of the camera", lambda frame, *_: frame.slanted and frame.distance is None, Condition.near(lambda frame: (frame.distance,), share=0.25)),
    Condition(
        "thickness",
        (Attribute.LIGHT_WITHIN,),
        "no thickness the light crosses, as `--thickness` states one",
        lambda frame, *_: frame.light is Light.TRANSMITTED and frame.form is not Form.OBJECT and frame.thickness is None,
        Condition.near(lambda frame: (frame.thickness,), share=0.05),
    ),
    Condition("backdrop", agrees=Condition.near(lambda frame: (frame.backdrop or 0.0,), share=0.05)),
    Condition("size", (Attribute.DETAIL,), f"fewer than {CROP} pixels a side", lambda frame, medium, _: medium.lit and min(frame.native[2:]) < CROP),
    Condition(
        "density",
        (Attribute.DETAIL,),
        "fewer pixels than the reference",
        lambda frame, _, beside: frame.side is Side.CANDIDATE and beside.native[2] > 1.01 * beside.columns and max(beside.columns, beside.rows) < frame.shot.pixels[0],
    ),
    Condition(
        "cadence",
        (Attribute.MOTION,),
        "no cadence, as `--rate` states one",
        lambda frame, *_: frame.moving and None in {frame.rate, frame.time},
        lambda own, other: own.rate is None or other.rate is None or abs(math.remainder(max(own.rate, other.rate), min(own.rate, other.rate))) <= 0.02 * max(own.rate, other.rate),
    ),
    Condition(
        "pace", (Attribute.MOTION,), "fewer pictures a second than the reference", lambda frame, _, beside: frame.side is Side.CANDIDATE and (frame.rate or math.inf) < 0.98 * (beside.rate or 0.0)
    ),
    Condition(
        "speed", (Attribute.MOTION,), "no word on how far motion is slowed", lambda frame, *_: frame.moving and frame.slowdown is None, Condition.near(lambda frame: (frame.slowdown,), share=0.05)
    ),
)

# --- [OPERATIONS] -----------------------------------------------------------------------


def _lights(frame: Frame, medium: Medium, /) -> int:
    """How many lights a picture can have been taken in, none where it brings a light of its own."""
    return len(frame.shot.lights) if frame.view is not None or frame.channel is not None else len(Light) if medium.lit else int(frame.light is not None)


def differences(own: Frame, other: Frame, /) -> tuple[str, ...]:
    """Names what keeps two pictures from standing beside each other at any scale or crop, leaving to coverage what one side states nothing of."""
    return tuple(condition.name for condition in CONDITIONS if not condition.agrees(own, other))


def requested(side: Side, views: Iterable[View], /, *, thickness: float | None = None, pixels: int | None = None) -> Iterator[Frame]:
    """Lists every picture of some views, as a producer without a photograph to follow takes them, a full still at `pixels` a side where given."""

    def taken(first: Frame, index: int, count: int, /) -> Frame:
        shot = first.shot
        columns, rows = (pixels, pixels) if pixels is not None and shot.pixels == (STILL, STILL) else shot.pixels
        width = None if shot.across is None else shot.across * shot.closing(index / max(count - 1, 1))
        moment = None if shot.rate is None else index / shot.rate
        crossed = thickness if first.light is Light.TRANSMITTED else None
        return copy.replace(first, index=None if moment is None else index, time=moment, rate=shot.rate, width=width, thickness=crossed, columns=columns, rows=rows)

    return (
        taken(Frame.of(side, stated, place=place), index, count)
        for view in views
        for count in (max(1, round(view.shot.seconds * (view.shot.rate or 0.0))),)
        for place in range(view.shot.places)
        for stated in taken_in(view, opaque=thickness is None)
        for index in range(count)
    )
