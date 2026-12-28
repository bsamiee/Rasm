"""Rig in the one form native code lists and every host saves: lamps, cards and a sky by angles and stops, the picture it shows, the stock ones by name, and its files."""

from collections.abc import Mapping
from functools import partial
import math
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, Final, Literal, Self

from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import ArrayLike, NDArray

from rasm.lighting_design.looks import is_look, laid, named_looks
from rasm.lighting_design.references.setups import Blinds, Dapples, Gel, Highlight, ReferenceLighting, Rim
from rasm.lighting_design.rigs.emitters import Angle, LightRole
from rasm.lighting_design.rigs.skies import ClearSky, Haze
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, BT709_XYZ_TO_RGB, Rgb, WhitePoint
from rasm.records.faults import converted_value, Fault, Outcome, Reason
from rasm.records.fields import Finite, NonNegative, Positive, Unit
from rasm.records.files import atomic_write, read_bytes

# --- [VALUES] ---------------------------------------------------------------------------

_LUMINANCE: Final = BT709_RGB_TO_XYZ[1]
_MATTE: Final = math.pi**2 / 8.0

# --- [TYPES] ----------------------------------------------------------------------------


class _Standing(msgspec.Struct, frozen=True, kw_only=True):
    azimuth: Finite
    elevation: Finite
    distance: NonNegative
    size: NonNegative
    aspect: Positive

    @property
    def angle(self) -> Angle:
        """Way to it from the target."""
        return _way(self.azimuth, self.elevation)


class StatedCard(_Standing, frozen=True, kw_only=True):
    """Card that faces the target from some radii of it, `size` the angle its width covers and `color` the light it returns."""

    color: Rgb


class StatedLamp(_Standing, frozen=True, kw_only=True):
    """Lamp whose `stops` count against the illuminance of the rig whatever its gel, at the distance of the rig where its own is 0."""

    role: LightRole
    shape: Literal["ellipse", "rectangle", "sphere", "tube", "distant"]
    edge: Positive
    fade: Positive
    focus: Finite
    beam: Positive
    blend: Unit
    stops: Annotated[float, msgspec.Meta(ge=-1022.0, le=32.0)]
    temperature: NonNegative
    gel: Gel

    @property
    def glow(self) -> Highlight:
        """Glow it has in a picture, whose middle faces the camera and whose edges face aside."""
        right, up, back = self.angle.direction
        aside, reach = math.hypot(right, up), 2.0 / math.pi * math.acos(min(max(back, -1.0), 1.0))
        center = (reach * right / aside, reach * up / aside) if aside > 1e-6 else (0.0, reach)
        gel, intensity = Gel.of(math.exp2(self.stops) * shining(self.temperature, self.gel.color))
        return Highlight(center=center, sharpness=max(_softness(self.size) + _MATTE * self.focus, 0.0), intensity=intensity, gel=gel)

    @classmethod
    def glowing(cls, center: tuple[float, float], sharpness: float, light: NDArray[numpy.float64], /) -> Self:
        """Returns the softbox whose glow in a picture has this middle, sharpness and light."""
        (x, y), length = center, math.hypot(*center)
        turn = min(length, 2.0) * math.pi / 2.0
        side = math.sin(turn) / length if length else 0.0
        spread = max(2.0 / sharpness - 2.0 / _MATTE, 0.0) if sharpness else 1.0
        size = min(max(math.pi * math.sqrt(spread), _SUN.size), math.radians(70.0))
        return msgspec.structs.replace(
            msgspec.convert(laid("light_rig_lamp", "softbox"), cls),
            role=LightRole.ACCENT,
            azimuth=math.atan2(side * x, math.cos(turn)),
            elevation=math.asin(min(max(side * y, -1.0), 1.0)),
            size=size,
            focus=(sharpness - _softness(size)) / _MATTE,
            stops=math.log2(float(light @ _LUMINANCE)),
            gel=Gel.of(light)[0],
        )


class StatedSky(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """Light from every side, and the sun of a clear day. `level` is the light it puts on a level card over the illuminance of the rig, or over what a clear day gives, and `ground` the share of the light on level ground that comes back."""

    kind: Literal["overcast", "clear"]
    level: NonNegative
    horizon: Positive
    ground: Unit
    azimuth: Finite
    elevation: Finite
    haze: Haze
    altitude: Finite
    sun: NonNegative
    temperature: NonNegative
    gel: Gel

    @property
    def clear(self) -> ClearSky:
        """Measured sky of its day."""
        return ClearSky(sun=_way(self.azimuth, self.elevation), haze=self.haze, altitude=self.altitude)


class StatedRoom(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True, omit_defaults=True):
    """Surroundings of a rig without a sky, in light a white card shows as 1: that from above, of which `ground` is the share from below, a glow along the horizon and an upright strip."""

    sky: Rgb
    ground: Unit
    horizon: Rgb = (0.0, 0.0, 0.0)
    horizon_height: Finite = 0.0
    softbox: Rgb = (0.0, 0.0, 0.0)
    softbox_side: Finite = 0.0
    horizon_width: NonNegative = 0.0
    softbox_width: NonNegative = 0.0
    gradation: NonNegative = 0.0

    @property
    def mean(self) -> NDArray[numpy.float64]:
        """Light it shows on average over every direction, by primary."""

        def band(center: float, width: float) -> float:
            return width * (1.0 - (math.exp((center - 1.0) / width) + math.exp((-1.0 - center) / width)) / 2.0) if width else 0.0

        above = 0.5 + (self.gradation - 1.0) * 0.238149 if self.gradation else 0.5
        raised = 0.5 + 0.075 / (math.pi * max(math.sqrt(max(1.0 - self.softbox_side**2, 0.0)), 0.45))
        shares = above + self.ground / 2.0, band(self.horizon_height, self.horizon_width), raised * band(self.softbox_side, self.softbox_width)
        return numpy.asarray(numpy.asarray(shares) @ (self.sky, self.horizon, self.softbox), dtype=numpy.float64)


class StatedRig(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True, omit_defaults=True):
    """Lamps, cards and a sky around a target of any size, and what a picture of their light shows beside them. What it leaves out gives no light.

    A card that faces a lamp of 0 stops takes `illuminance` lux, and at 0 the rig is exposed for a card that faces the sun of its day, or for a level one where the sky gives more.
    A photograph it follows has its colors multiplied by `tint`, its lamps stay white by `keeps_color`, and its fill stays at its own stops by `keeps_fill`.
    """

    distance: Annotated[float, msgspec.Meta(ge=1.0)]
    sky: StatedSky
    illuminance: NonNegative
    mirrored: Literal[0, 1] = 0
    room: StatedRoom | None = None
    lamps: tuple[StatedLamp, ...] = ()
    cards: tuple[StatedCard, ...] = ()
    gradient: tuple[Finite, Finite] = (0.0, 0.0)
    rim: Rim | None = None
    vignette: Unit = 0.0
    blinds: Blinds | None = None
    dapples: Dapples | None = None
    tint: Rgb = (0.0, 0.0, 0.0)
    keeps_color: Annotated[float, msgspec.Meta(ge=-1.0, le=1.0)] = 0.0
    keeps_fill: Unit = 0.0

    @classmethod
    def of(cls, picture: ReferenceLighting, /) -> Self:
        """Returns the rig that shows a picture of light."""
        whole = float(numpy.asarray(picture.tint.color) @ _LUMINANCE)
        lamps = tuple((lamp, light) for lamp in picture.highlights if float((light := lamp.intensity * numpy.asarray(lamp.gel.color)) @ _LUMINANCE) > 0.0)
        dapples, rim = picture.dapples, picture.rim
        return msgspec.structs.replace(
            msgspec.convert(_UNLIT, cls),
            sky=msgspec.convert(laid("light_sky", "even") | {"level": whole * picture.level, "gel": Gel.of(numpy.asarray(picture.tint.color))[0]}, StatedSky),
            lamps=tuple(StatedLamp.glowing(lamp.center, lamp.sharpness, light) for lamp, light in lamps),
            gradient=(whole * picture.gradient[0], whole * picture.gradient[1]),
            rim=None if rim is None else msgspec.structs.replace(rim, amount=rim.amount * float(numpy.asarray(rim.gel.color) @ _LUMINANCE)),
            vignette=picture.vignette,
            blinds=picture.blinds,
            dapples=None if dapples is None else msgspec.structs.replace(dapples, intensity=whole * dapples.intensity, intensity_spread=whole * dapples.intensity_spread),
        )

    # --- [LIGHT]

    @property
    def side(self) -> Literal[-1, 1]:
        """Side of the camera its angles count toward, 1 for the right."""
        return -1 if self.mirrored else 1

    @property
    def exposure(self) -> tuple[float, NDArray[numpy.float64]]:
        """Lux on a white card that shows as 1, and by primary what the sun of a clear day gives a card that faces it and its sky a level one over that, 0 without a clear day."""
        sky = self.sky
        shares = (sky.sun if sky.elevation >= 0.0 else 0.0, sky.level) if sky.kind == "clear" else (0.0, 0.0)
        light = sky.clear.light * numpy.asarray(shares)[:, None]
        whole = self.illuminance or float((light @ _LUMINANCE).max())
        return whole, light / (whole or 1.0)

    @property
    def lit(self) -> tuple[StatedLamp, ...]:
        """Its lamps on the side they stand, the sun of a clear day first."""
        sun = self.exposure[1][0]
        day = (msgspec.structs.replace(_SUN, azimuth=self.sky.azimuth, elevation=self.sky.elevation, stops=math.log2(float(sun @ _LUMINANCE)), gel=Gel.of(sun)[0]),) if sun.any() else ()
        return tuple(msgspec.structs.replace(lamp, azimuth=self.side * lamp.azimuth) for lamp in (*day, *self.lamps))

    @property
    def beside(self) -> tuple[StatedLamp, ...]:
        """Lamps a scene has where its picture has a slope and a rim: a wide one on the brighter side and one behind."""
        (across, up), rim = self.gradient, self.rim
        steep = math.hypot(across, up)
        wide = (StatedLamp.glowing((self.side * across / steep, up / steep), 0.0, steep * self.open[1]),) if steep else ()
        back = () if rim is None or not rim.amount else (msgspec.structs.replace(StatedLamp.glowing((0.0, 1.55), _MATTE, rim.amount * shining(0.0, rim.gel.color)), role=LightRole.RIM),)
        return (*wide, *back)

    @property
    def open(self) -> tuple[float, NDArray[numpy.float64]]:
        """Light of its sky on a level card over the exposure, and its color at a luminance of 1."""
        sky, light = self.sky, self.exposure[1][1]
        clear = sky.kind == "clear"
        return float(light @ _LUMINANCE) if clear else sky.level, shining(sky.temperature, light * sky.gel.color if clear else sky.gel.color)

    @property
    def picture(self) -> ReferenceLighting:
        """Light of its lamps and sky as a picture without a subject, what the ground returns below and the sky above."""
        level, color = self.open
        tint, whole = Gel.of(color)
        ground, dapples, rim = self.sky.ground, self.dapples, self.rim
        return ReferenceLighting(
            tint=tint,
            level=whole * level * ground,
            gradient=(whole * self.side * self.gradient[0], whole * (self.gradient[1] + level * (1.0 - ground))),
            vignette=self.vignette,
            rim=None if rim is None or not rim.amount else msgspec.structs.replace(rim, amount=rim.amount / (float(numpy.asarray(rim.gel.color) @ _LUMINANCE) or 1.0)),
            blinds=self.blinds if self.blinds is not None and self.blinds.slats else None,
            dapples=None if dapples is None or not dapples.count else msgspec.structs.replace(dapples, intensity=whole * dapples.intensity, intensity_spread=whole * dapples.intensity_spread),
            highlights=tuple(lamp.glow for lamp in self.lit),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def shining(temperature: float, gel: ArrayLike, /) -> NDArray[numpy.float64]:
    """Returns the color of a glowing body through a gel at a luminance of 1, white light at a temperature of 0."""
    body = numpy.maximum(BT709_XYZ_TO_RGB @ WhitePoint(temperature=min(max(temperature, WhitePoint.coolest), WhitePoint.hottest)).xyz, 0.0) if temperature else numpy.ones(3)
    light = body * numpy.asarray(gel, dtype=numpy.float64)
    return numpy.asarray(light / (float(light @ _LUMINANCE) or 1.0), dtype=numpy.float64)


def _way(azimuth: float, elevation: float, /) -> Angle:
    return Angle(azimuth=math.remainder(azimuth, math.tau), elevation=min(max(elevation, -math.pi / 2.0), math.pi / 2.0))


def _softness(size: float, /) -> float:
    """Returns the sharpness of the glow a matte ball shows under an even lamp of an angular size."""
    return _MATTE / (1.0 + 0.5 * _MATTE * (size / math.pi) ** 2)


# --- [FILES]


def read_rig(path: Path, /) -> Outcome[tuple[str, StatedRig]]:
    """Reads a saved rig with its name, from a file that holds the rig alone and is named for it, or one that holds `Name` beside the rig in `Value`."""

    def named(saved: object) -> Outcome[tuple[str, StatedRig]]:
        name, look = (saved["Name"], saved["Value"]) if is_look(saved) and saved.keys() >= {"Name", "Value"} else (path.stem, saved)
        stated = {key: value for key, value in look.items() if key != "name"} if is_look(look) else look
        whole = catch(laid, exception=KeyError)("light_rig", stated, _UNLIT).map_error(lambda error: Fault.of(Reason.ABSENT, path, member=error.args[0]))
        return whole.bind(lambda held: converted_value(tuple[str, StatedRig], path, (name, {**_DARK, **held})))

    return read_bytes(path).bind(lambda data: catch(msgspec.json.decode, exception=msgspec.DecodeError)(data).map_error(partial(Fault.of, Reason.UNREADABLE, path))).bind(named)


def write_rig(path: Path, rig: StatedRig, /) -> Outcome[Path]:
    """Writes a rig every host opens, under the name of its file."""
    return atomic_write(path, msgspec.json.format(msgspec.json.encode(rig), indent=4))


# --- [COMPOSITION] ----------------------------------------------------------------------

_SUN: Final = msgspec.convert(laid("light_rig_lamp", "sun"), StatedLamp)
_UNLIT: Final = laid("light_rig", {"base": "unlit", "sky": "none"})
_DARK: Final[Mapping[str, object]] = {"illuminance": 0.0, "sky": _UNLIT["sky"]}
"""What a stock look that leaves its exposure or its sky out stands for."""

RIGS: Final[Mapping[str, StatedRig]] = MappingProxyType(named_looks("light_rig", lambda look: msgspec.convert({**_DARK, **look}, StatedRig)))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RIGS", "StatedCard", "StatedLamp", "StatedRig", "StatedRoom", "StatedSky", "read_rig", "write_rig"]
