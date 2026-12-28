"""One picture of one side with all that decides what may stand beside it: its scale, camera, light, thickness, exposure and place in its source."""

from collections.abc import Iterable, Iterator
from enum import auto, StrEnum
import math
from typing import Annotated, Self

import msgspec

from rasm.mahak.views.lights import Light, Rig
from rasm.mahak.views.shots import Channel, CROP, Form, View
from rasm.records.fields import Finite, NonNegative, Positive, Unit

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


class Scale(StrEnum):
    """How the width of a picture is known: by a person, a file beside it or an instrument, from the lens and focus of its camera, or by nobody."""

    STATED = auto()
    ESTIMATED = auto()
    ASSUMED = auto()


class Conditions(msgspec.Struct, frozen=True, kw_only=True, omit_defaults=True):
    """What decides which pictures may stand beside each other, None for what nobody states.

    `specimen` names the thing a picture shows, which all crops of one photograph share. `index` counts the pictures
    of a clip, `time` its seconds and `slowdown` how many times slower than life it plays. `width` is the meters its columns span, as `scale` knows them, `distance` those
    from the camera to its middle and `thickness` those light crosses in it. `elevation` is the camera's height above
    the surface in degrees, and `rig` states lamps that stand apart from those of its `light`.
    """

    specimen: str = ""
    view: View | None = None
    light: Light | None = None
    rig: Rig | None = None
    channel: Channel | None = None
    setting: Annotated[str, msgspec.Meta(max_length=64, pattern=r"^[\w.-]*$")] = ""
    index: int | None = None
    time: NonNegative | None = None
    rate: Positive | None = None
    slowdown: Positive | None = 1.0
    form: Form | None = None
    width: Positive | None = None
    scale: Scale = Scale.STATED
    elevation: Annotated[float, msgspec.Meta(ge=-90, le=90)] | None = None
    distance: Positive | None = None
    thickness: Positive | None = None
    origin: tuple[Finite, Finite] | None = None


class Frame(Conditions, frozen=True, kw_only=True):
    """One picture at one pixel for each pixel a judge sees.

    A frame without a view stands beside the reference at the texel size of the coarser of both. `source` names the
    content of the file it comes from and `content` that of the picture alone. `place` counts the places of one thing
    and `crop` the crops at full size from 1. `backdrop` is the meters behind the thing at which a ruled grid stands
    for light to bend. `white` is the linear Rec.709 a white surface square to the light reads, which holds both
    exposure and color balance. `bounds` is the part of the source it shows, and `resolution` the pixels of the source
    its shorter side holds.
    """

    side: Side
    source: str = ""
    content: str = ""
    place: int = 0
    crop: int = 0
    backdrop: float | None = None
    white: tuple[float, float, float] | None = None
    columns: int = 0
    rows: int = 0
    resolution: int | None = None
    bounds: tuple[float, float, float, float] | None = None

    # --- [IDENTITY]

    @property
    def moving(self) -> bool:
        """Whether the frame belongs to a clip, including sequences with no stated rate."""
        return self.time is not None or self.index is not None

    @property
    def sample(self) -> str:
        """The thing the frame shows. Pictures of one sample prove no more than one of them."""
        return self.specimen or self.source

    @property
    def identity(self) -> tuple[object, ...]:
        """What its pixels follow from: the picture it is cut out of, the part and the size."""
        return self.content, self.bounds, self.columns, self.rows

    @property
    def condition(self) -> Light | Channel | str | None:
        """What its view is shown in here, as the view counts it."""
        match self.view:
            case View(shot=shot):
                kind = next(iter(shot.conditions), None)
            case None:
                return None
        match kind:
            case Light():
                return self.light
            case Channel():
                return self.channel
            case str():
                return self.setting or None
            case None:
                return None

    @property
    def track(self) -> tuple[str, str, bool, int, str]:
        """Keeps changes of light and place together for stills and separate for clips."""
        return self.view or "", self.setting, self.moving, self.place if self.moving else 0, (self.light or self.channel or "") if self.moving else ""

    @property
    def match(self) -> str:
        """Name shared by both sides of a view, down to the crop and the moment."""
        numbered = (f"{key}{number}" for key, number in (("crop", self.crop), ("place", self.place)) if number)
        moment = f"frame{self.index}" if self.index is not None else f"{self.time:.6f}s" if self.time is not None else None
        return "-".join(filter(None, (self.view, self.light, self.channel, self.setting, *numbered, moment)))

    @property
    def file(self) -> str:
        """Name of the picture inside its comparison."""
        return f"{'-'.join(filter(None, (self.side, self.match)))}.png"

    @property
    def description(self) -> str:
        """Observable viewing conditions without producer identity or attribution."""
        amounts = (("m across", self.width), ("° elevation", self.elevation), ("m thick", self.thickness), ("s", self.time), ("fps", self.rate), ("frame", self.index))
        return ", ".join((
            f"{self.columns} by {self.rows} px",
            *(item for item in (self.view, self.light, self.form, self.channel, self.setting) if item),
            *(f"{amount:g} {unit}" for unit, amount in amounts if amount is not None),
            *(f"crop {number}" for number in (self.crop,) if number),
        ))

    # --- [CAMERA]

    @property
    def lighting(self) -> Rig | None:
        """The lamps and sky it was taken in, those of its light in its view unless stated."""
        match self.rig, self.light:
            case None, Light() as light:
                return light.rig if self.view is None else self.view.shot.lighting(light, self.time or 0.0)
            case rig, _:
                return rig

    @property
    def span(self) -> float | None:
        """Meters its longer side spans."""
        return None if self.width is None else self.width * max(self.columns, self.rows) / self.columns

    @property
    def footprint(self) -> float:
        """Side in meters of the surface its camera takes in, up to twice what it spans as it looks along the plane, and twice around an object."""
        match self.elevation:
            case _ if self.form is Form.OBJECT:
                share = 2.0
            case float(angle) if angle < 90.0:
                share = min(2.0, 1.2 / max(math.sin(math.radians(angle)), 0.1))
            case _:
                share = 1.0
        return share * (self.span or 0.0)

    @property
    def pitch(self) -> float | None:
        """Meters per pixel where the viewing plane admits a uniform scale."""
        return self.width / self.columns if self.width is not None and self.elevation in {None, 90.0} else None

    def position(self, x: float, y: float, /) -> tuple[float, float] | None:
        """Specimen coordinates in meters from a point measured from the top-left edge."""
        pitch = self.pitch
        return (self.origin[0] + x * pitch, self.origin[1] + y * pitch) if pitch is not None and self.origin is not None else None

    # --- [PARTS]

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

    def cut(self, region: tuple[float, float, float, float], size: tuple[int, int], /, *, crop: int = 0) -> Self:
        """Shows a region of the frame at a size of its own, keeping its place in the source and on the specimen."""
        (x, y, wide, high), (columns, rows) = region, size
        left, top, width, height = self.native
        dx, dy = width / self.columns, height / self.rows
        held = self.resolution if self.resolution is not None else min(self.columns, self.rows)
        return msgspec.structs.replace(
            self,
            crop=crop or self.crop,
            columns=columns,
            rows=rows,
            bounds=(left + dx * x, top + dy * y, wide * dx, high * dy),
            resolution=min(columns, rows, round(held * min(wide, high) / min(self.columns, self.rows))),
            origin=self.position(x, y),
            width=self.width * wide / self.columns if self.width is not None else None,
        )

    # --- [STATEMENTS]

    @property
    def unsettled(self) -> tuple[str, ...]:
        """What decides its look and neither its producer states nor its pixels settle: a width nobody measured, exposure and lamps under a light, and the distance of a camera that looks along the plane."""
        lit = self.light is not None
        held = {
            "width": self.width is not None and self.scale is not Scale.STATED,
            "exposure": lit and self.white is None,
            "lamps": self.light in {Light.SUN, Light.STUDIO, Light.RAKING} and self.rig is None,
            "camera distance": self.footprint > (self.span or 0.0) and self.distance is None,
        }
        return tuple(name for name, open_ in held.items() if open_)


# --- [OPERATIONS] -----------------------------------------------------------------------


def differences(first: Frame, second: Frame, /) -> tuple[str, ...]:
    """Names what keeps two pictures from standing beside each other at any scale or crop, leaving what nothing settles on one side to coverage."""

    def alike(left: float | None, right: float | None, /, *, share: float = 0.0, within: float = 0.0) -> bool:
        return left is right if left is None or right is None else math.isclose(left, right, rel_tol=share, abs_tol=within)

    rigs, whites, distances, speeds = (first.rig, second.rig), (first.white, second.white), (first.distance, second.distance), (first.slowdown, second.slowdown)
    held = {
        "form": first.form is second.form,
        "elevation": alike(first.elevation, second.elevation, within=2.0),
        "distance": None in distances or alike(*distances, share=0.25),
        "thickness": alike(first.thickness, second.thickness, share=0.05),
        "backdrop": alike(first.backdrop, second.backdrop, share=0.05),
        "light": rigs[0] is None or rigs[1] is None or rigs[0].alike(rigs[1]),
        "exposure": whites[0] is None or whites[1] is None or all(alike(own, real, share=0.07) for own, real in zip(*whites, strict=True)),
        "cadence": alike(first.rate, second.rate, share=0.02),
        "speed": None in speeds or alike(*speeds, share=0.05),
    }
    return tuple(name for name, same in held.items() if not same)


def requested(side: Side, views: Iterable[View], /, *, thickness: float | None = None) -> Iterator[Frame]:
    """Lists every picture a complete study holds of some views, as a producer without a photograph to follow takes them."""

    def shown(view: View, place: int, condition: Light | Channel | str | None, index: int, /) -> Frame:
        shot = view.shot
        time = index / shot.rate if shot.rate is not None else None
        return Frame(
            side=side,
            view=view,
            light=condition if isinstance(condition, Light) else None,
            channel=condition if isinstance(condition, Channel) else None,
            setting=condition if type(condition) is str else "",
            place=place,
            index=None if time is None else index,
            time=time,
            rate=shot.rate,
            form=shot.form,
            width=None if shot.across is None else shot.across * shot.closing(time or 0.0),
            elevation=shot.elevation,
            thickness=thickness if condition is Light.TRANSMITTED else None,
            columns=shot.pixels[0],
            rows=shot.pixels[1],
            resolution=min(shot.pixels),
        )

    return (
        shown(view, place, condition, index)
        for view in views
        for place in range(view.shot.places)
        for condition in view.shot.asked(thickness)
        for index in range(max(1, round(view.shot.seconds * (view.shot.rate or 0.0))))
    )
