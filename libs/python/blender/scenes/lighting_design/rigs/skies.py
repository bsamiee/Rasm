"""What surrounds a rig: an overcast sky, a clear one with its sun and a photographed one, each by the light it puts on level ground, and a room."""

from functools import cached_property, reduce
import math
from pathlib import Path
from typing import Annotated, ClassVar, Final

from expression import Option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.lighting_design.looks import laid
from rasm.lighting_design.rigs.emitters import Angle, PLACES, SHARES
from rasm.rasters.arithmetic import ARRAYS, Elementwise, Namespace, smoothstep
from rasm.rasters.camera.panoramas import Equirectangular, Fisheye, MirrorBall
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, BT709_XYZ_TO_RGB, Rgb, WhitePoint
from rasm.rasters.color.processors import luma, space_processor
from rasm.rasters.files.buffers import fitted
from rasm.rasters.files.images import read_file
from rasm.records.faults import combined, Outcome
from rasm.records.fields import Bearing, Finite, NonNegative, Positive, Unit
from rasm.records.structs import ArrayRecord, Case

# --- [TYPES] ----------------------------------------------------------------------------

type Haze = Annotated[float, msgspec.Meta(ge=0.0, le=1.5)]
type Projection = Equirectangular | MirrorBall | Fisheye

# --- [TABLES]


class _Daylight(msgspec.Struct, frozen=True, kw_only=True):
    clear: float
    thinning: float
    elevations: tuple[float, ...]
    depths: tuple[float, ...]
    sun: tuple[float, ...]
    sky: tuple[float, ...]


# --- [MODELS]


class OvercastSky(Case, frozen=True, kw_only=True):
    """Clouds over the whole sky, `stops` the exposure they alone give a level card against the rig's, `horizon` the light there over that overhead: 1 for an even sky.

    `ground` is the share of the light on level ground that comes back from below. Where it is left out, the light of the horizon goes on.
    """

    file: ClassVar[None] = None
    sun: ClassVar[None] = None

    horizon: Positive = msgspec.convert(laid("shading_light_sky", "overcast")["horizon"], float)
    ground: Unit | None = None
    temperature: Positive | None = None
    color: Rgb = (1.0, 1.0, 1.0)
    stops: Finite = 0.0

    @property
    def level(self) -> float:
        """Light it puts on a level card over that from overhead."""
        return 2.0 * math.pi * float((SHARES * PLACES) @ self.gradation(PLACES, ARRAYS))

    @property
    def fallen(self) -> NDArray[numpy.float64]:
        """Light on level ground by primary, over what the sky puts there."""
        return numpy.ones(3)

    def gradation[V: Elementwise, B](self, rise: V, ns: Namespace[V, B], /) -> V:
        """Returns the light at a height over that overhead, by the sine of the height above zero, after the gradation of the CIE for general skies."""
        return self.horizon + (1.0 - self.horizon) * ns.exp2(0.54 * math.log2(math.e) * (1.0 - 1.0 / rise))


class ClearSky(Case, frozen=True, kw_only=True, dict=True):
    """Scattered light of a sun, `stops` the exposure it alone gives a level card against the rig's, `haze` the optical depth of dust and mist straight up, 0.02 on a high mountain, 0.15 on a summer day and 0.45 over a city, and `altitude` meters above the sea.

    `ground` is the share of the light on level ground that comes back from below, that of its sun too, of which `sunlit` is the share that arrives there over that of the sky. Where it is left out, the light of the horizon goes on.
    """

    file: ClassVar[None] = None

    sun: Angle = Angle(elevation=math.pi / 4.0)
    haze: Haze = msgspec.convert(laid("shading_light_sky", "clear")["haze"], float)
    altitude: Finite = 0.0
    ground: Unit | None = None
    sunlit: NonNegative = 1.0
    color: Rgb = (1.0, 1.0, 1.0)
    stops: Finite = 0.0

    @cached_property
    def light(self) -> NDArray[numpy.float64]:
        """Lux by primary of linear Rec.709, of the sun on a card facing it and of the sky alone on a level one, as rows. The sky fades under the horizon as dusk does, down to a sun at -6 degrees."""
        depth, sunk = _DAYLIGHT.clear + self.haze - _DAYLIGHT.thinning * self.altitude, max(-math.degrees(self.sun.elevation), 0.0)
        across, down = (numpy.array([numpy.interp(at, knots, hat) for hat in numpy.eye(knots.size)]) for at, knots in zip((self.sun.elevation, depth), _KNOTS, strict=True))
        light = numpy.asarray(numpy.exp(numpy.einsum("i,j,kijl->kl", across, down, _LIGHT) - [[0.0], [0.6 * sunk**1.2]]), dtype=numpy.float64)
        light.setflags(write=False)
        return light

    @property
    def level(self) -> float:
        """Lux it puts on a level card."""
        return float(self.light[1] @ BT709_RGB_TO_XYZ[1])

    @property
    def fallen(self) -> NDArray[numpy.float64]:
        """Light of its sun and its own on level ground by primary, over what the sky puts there and before its color, which the light of the sun does not have."""
        beam, above = self.light
        reached = self.sunlit * max(math.sin(self.sun.elevation), 0.0)
        return numpy.asarray((above + reached * beam / numpy.maximum(self.color, 2.0**-20)) / self.level, dtype=numpy.float64)

    def scattered(self, air: NDArray[numpy.float64], /) -> tuple[float, NDArray[numpy.float64]]:
        """Returns what a host multiplies its own air without haze by, and by primary what it multiplies `haze_light` by, for the lux of this sky. `air` is what the first puts on a level card by primary."""
        rises, height = PLACES[:, None], self.sun.elevation
        toward = math.sin(height) * rises + math.cos(height) * numpy.sqrt(1.0 - rises**2) * numpy.cos(PLACES * math.pi)
        level = 2.0 * math.pi * float((SHARES * PLACES) @ haze_light(toward, rises, ARRAYS) @ SHARES)
        clear = 0.05 / (self.haze + 0.05) * self.level / float(air @ BT709_RGB_TO_XYZ[1])
        return clear, numpy.maximum(self.light[1] - clear * air, 0.0) / level


class PhotographedSky(Case, frozen=True, kw_only=True):
    """Panorama of a sky with its surroundings, `stops` the exposure it alone gives a level card against the rig's.

    `sun` is where its brightest light, a sun or a glow, stands around the target, and `bearing` where that light stands in the picture, from its middle toward its right. `white_balance` is the temperature it was developed at.
    Light above `brightest`, in the picture's own units, is cut, as that of a sun a lamp stands for. `level` is what the rest puts on a level card in those units, read from the file when a rig that leaves it out is placed.
    """

    file: str
    sun: Angle = Angle()
    bearing: Bearing = 0.0
    white_balance: Positive | None = None
    brightest: Positive | None = None
    level: Positive | None = None
    projection: Projection = Equirectangular()
    color: Rgb = (1.0, 1.0, 1.0)
    stops: Finite = 0.0

    @property
    def turn(self) -> float:
        """Angle the picture is turned by toward the camera's right, its middle away from the camera at zero."""
        return self.sun.azimuth + self.bearing - math.pi

    @property
    def balance(self) -> NDArray[numpy.float64]:
        """Factors of red, green and blue that give white back the color of daylight at that temperature."""
        white = numpy.ones(3) if self.white_balance is None else BT709_XYZ_TO_RGB @ WhitePoint(temperature=self.white_balance, duv=0.0032).xyz
        return numpy.asarray(white / white[1], dtype=numpy.float64)

    def picture(self, config: PyOpenColorIO.Config, /) -> "Outcome[SkyPicture]":
        """Reads its light by direction, shrunk to 2,048 pixels across, which keeps a sun whole."""

        def seen(plane: NDArray[numpy.float32], weights: NDArray[numpy.float64]) -> SkyPicture:
            (rows, columns), values = plane.shape[:2], numpy.nan_to_num(plane[..., :3].astype(numpy.float64), posinf=float(numpy.finfo(numpy.float16).max))
            across, up = numpy.meshgrid((numpy.arange(columns) + 0.5) / columns, (rows - numpy.arange(rows) - 0.5) / rows)
            right, over, back, held = self.projection.to_ray((across, up, numpy.ones_like(across)), ARRAYS)
            rays = numpy.stack((right, over, -back), axis=-1)
            down, beside = numpy.gradient(rays, axis=(0, 1))
            solid = numpy.linalg.norm(numpy.cross(beside, down), axis=-1) * held * (rays[..., 1] > 0.0)
            return SkyPicture(rays=rays, light=numpy.maximum(values, 0.0), solid=solid, weights=weights * self.balance)

        linear = PyOpenColorIO.ROLE_SCENE_LINEAR
        pixels = read_file(Path(self.file), config).bind(lambda file: space_processor(config, file.colorspace, linear).map(lambda cpu: file.transformed(cpu, linear).rgba()))
        return combined(pixels.bind(lambda plane: fitted(plane, (2048, 2048), filtername="box")), luma(config)).map(seen)


class Room(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True, omit_defaults=True):
    """Light around a rig without a sky, a white card in it showing as 1: from above, of which `ground` is the share from below, along the horizon and from an upright strip.

    The glow and the strip stand at the sine of a height and at the share of a direction to the right, and fall to a third over their widths. With a `gradation` the light from above is that of a sky with this horizon, and the ground lies even under it.
    """

    sky: Rgb
    ground: Unit
    horizon: Rgb = (0.0, 0.0, 0.0)
    horizon_height: Finite = 0.0
    softbox: Rgb = (0.0, 0.0, 0.0)
    softbox_side: Finite = 0.0
    horizon_width: NonNegative = 0.0
    softbox_width: NonNegative = 0.0
    gradation: NonNegative = 0.0

    def light[V: Elementwise, B](self, right: V, rise: V, ns: Namespace[V, B], /) -> tuple[tuple[Rgb, V], ...]:
        """Returns the color of each light it has and how much of it shows in a direction, by the share to the right and the sine of the height."""

        def risen(least: float, most: float) -> V:
            return smoothstep(ns.minimum(ns.maximum((rise - least) / (most - least), 0.0), 1.0))

        def near(place: V, middle: float, width: float) -> V:
            return ns.exp2(ns.abs(place - middle) * (-math.log2(math.e) / width))

        graded = OvercastSky(horizon=self.gradation) if self.gradation else None
        above = self.ground + (1.0 - self.ground) * risen(-0.75, 0.75) if graded is None else ns.where(ns.greater(rise, 0.0), graded.gradation(ns.maximum(rise, 0.002), ns), self.ground)
        glow = ((self.horizon, near(rise, self.horizon_height, self.horizon_width)),) if self.horizon_width else ()
        strip = ((self.softbox, near(right, self.softbox_side, self.softbox_width) * risen(-0.45, 0.3)),) if self.softbox_width else ()
        return (self.sky, above), *glow, *strip


class RoomSky(Case, frozen=True, kw_only=True):
    """Room a rig stands in, `stops` the exposure over the light it states, and `turn` the angle its front turns by toward the camera's right."""

    file: ClassVar[None] = None
    sun: ClassVar[None] = None
    level: ClassVar[float] = math.pi

    room: Room
    turn: Bearing = 0.0
    color: Rgb = (1.0, 1.0, 1.0)
    stops: Finite = 0.0


type Sky = OvercastSky | ClearSky | PhotographedSky | RoomSky


class SkyPicture(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Light of a photographed sky by pixel: rays to the right, up and into its middle, which its angles count from, light, solid angle above the horizon, and what each primary weighs in luminance."""

    rays: NDArray[numpy.float64]
    light: NDArray[numpy.float64]
    solid: NDArray[numpy.float64]
    weights: NDArray[numpy.float64]

    @property
    def glow(self) -> Angle:
        """Way to the middle of its light."""
        return Angle.toward(*self._middle(self.light @ self.weights).tolist())

    def level(self, brightest: float | None) -> float:
        """Returns the light it puts on a level card with nothing brighter than a limit."""
        light = self.light if brightest is None else numpy.minimum(self.light, brightest)
        return float((light @ self.weights * self.solid * self.rays[..., 1]).sum())

    def sun(self, contrast: float) -> Option[tuple[Angle, NDArray[numpy.float64], float]]:
        """Finds a sun that outshines the sky beside it by a contrast: the way to it, its light by primary on a card facing it, and the brightest primary beside it."""
        luminance, reach = self.light @ self.weights, math.cos(math.radians(0.8))
        brightest = self.rays.reshape(-1, 3)[(luminance * (self.solid > 0.0)).argmax()]
        toward = reduce(lambda way, _: self._middle(luminance * (self.rays @ way > reach)), range(3), brightest)
        apart = numpy.where(self.solid > 0.0, numpy.arccos(numpy.clip(self.rays @ toward, -1.0, 1.0)), math.pi)
        disc, ring = apart < math.radians(1.2), numpy.abs(apart - math.radians(1.6)) <= math.radians(0.4)
        beside = numpy.median(self.light[ring], axis=0) if ring.any() else numpy.zeros(3)
        found = Angle.toward(*toward.tolist()), numpy.asarray(self.solid[disc] @ (self.light[disc] - beside), dtype=numpy.float64), float(beside.max())
        return Some(found).filter(lambda _: float(luminance[disc].max(initial=0.0)) > contrast * float(beside @ self.weights))

    def _middle(self, luminance: NDArray[numpy.float64], /) -> NDArray[numpy.float64]:
        pull = numpy.einsum("ij,ijk->k", luminance * self.solid, self.rays)
        return numpy.asarray(pull / (float(numpy.linalg.norm(pull)) or 1.0), dtype=numpy.float64)


# --- [VALUES] ---------------------------------------------------------------------------

CLEAR_HAZE: Final = ClearSky().haze

_DAYLIGHT: Final = msgspec.convert(laid("shading_light_daylight", "measured"), _Daylight)
_KNOTS: Final = (numpy.array(_DAYLIGHT.elevations), numpy.array(_DAYLIGHT.depths))
_LIGHT: Final = numpy.log(numpy.array((_DAYLIGHT.sun, _DAYLIGHT.sky))).reshape(2, len(_DAYLIGHT.elevations), len(_DAYLIGHT.depths), 3)

# --- [OPERATIONS] -----------------------------------------------------------------------


def haze_light[V: Elementwise, B](toward: V, rise: V, ns: Namespace[V, B], /) -> V:
    """Returns the light haze scatters by the cosine of the angle to the sun and the sine of the height, in units of its own: both lobes AERONET reads over cities and what is scattered more than once, more toward the horizon as the way through it is longer."""

    def lobe(share: float, anisotropy: float) -> V:
        apart = (1.0 + anisotropy**2) - 2.0 * anisotropy * toward
        return share * (1.0 - anisotropy**2) / (apart * ns.sqrt(apart))

    return (lobe(0.95, 0.624) + lobe(0.05, 0.963) + 0.9) / (rise + 0.4)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CLEAR_HAZE", "ClearSky", "Haze", "OvercastSky", "PhotographedSky", "Projection", "Room", "RoomSky", "Sky", "SkyPicture", "haze_light"]
