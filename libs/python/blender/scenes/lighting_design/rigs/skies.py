"""Skies by the light each puts on level ground: an overcast one, a clear one with its sun, and a photographed one."""

from collections.abc import Mapping
from functools import reduce
from importlib.resources import files
import math
from pathlib import Path
from typing import Annotated, Any, ClassVar, Final

from expression import Option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.lighting_design.rigs.emitters import Angle, PLACES, SHARES
from rasm.rasters.arithmetic import ARRAYS, Elementwise, Namespace
from rasm.rasters.camera.panoramas import Equirectangular, FisheyeEquidistant, FisheyeEquisolid, MirrorBall
from rasm.rasters.color.colorimetry import BT709_XYZ_TO_RGB, Rgb, WhitePoint
from rasm.rasters.color.processors import luma, space_processor
from rasm.rasters.files.buffers import fitted
from rasm.rasters.files.images import read_file
from rasm.records.faults import combined, Outcome
from rasm.records.fields import Bearing, Finite, Positive
from rasm.records.structs import ArrayRecord, Case

# --- [VALUES] ---------------------------------------------------------------------------

LIGHT_RIGS: Final = msgspec.json.decode(files().joinpath("light_rigs.json").read_bytes(), type=dict[str, dict[str, Any]])
CLEAR_HAZE: Final[float] = LIGHT_RIGS["imaging_studio_day"]["outdoor"]["haze"]

_DAYLIGHT: Final[Mapping[str, Any]] = LIGHT_RIGS["imaging_studio_daylight"]["measured"]
_ROWS: Final = numpy.array([(row["elevation"], row["depth"], *row["sun"], *row["sky"]) for row in _DAYLIGHT["rows"]], dtype=numpy.float64)
_ELEVATIONS: Final = numpy.unique(_ROWS[:, 0])
_DEPTHS: Final = numpy.unique(_ROWS[:, 1])
_LIGHT: Final = numpy.log(_ROWS[:, 2:]).reshape(_ELEVATIONS.size, _DEPTHS.size, 2, 3)

# --- [TYPES] ----------------------------------------------------------------------------

type Haze = Annotated[float, msgspec.Meta(ge=0.0, le=1.5)]
type Projection = Equirectangular | MirrorBall | FisheyeEquidistant | FisheyeEquisolid


class OvercastSky(Case, frozen=True, kw_only=True):
    """Clouds over the whole sky, `stops` the exposure they alone give a level card against the rig's.

    `horizon` is the light at the horizon over that overhead: 1 for an even sky, a third for the darkest standard one. Below the horizon it stays as it is there.
    """

    directions: ClassVar[tuple[tuple[float, float, float], ...]] = ()
    file: ClassVar[None] = None
    horizon: Positive = LIGHT_RIGS["imaging_studio_sky"]["overcast"]["horizon"]
    temperature: Positive | None = None
    color: Rgb = (1.0, 1.0, 1.0)
    stops: Finite = 0.0

    @property
    def level(self) -> float:
        """Light it puts on a level card over that from overhead."""
        return 2.0 * math.pi * float((SHARES * PLACES) @ self.gradation(PLACES, ARRAYS))

    def gradation[V: Elementwise, B](self, rise: V, ns: Namespace[V, B], /) -> V:
        """Returns the light at a height over that overhead, by the sine of the height above zero, after the gradation of the CIE for general skies."""
        return self.horizon + (1.0 - self.horizon) * ns.exp2(0.54 * math.log2(math.e) * (1.0 - 1.0 / rise))


class ClearSky(Case, frozen=True, kw_only=True):
    """Scattered light of a sun between the horizon and overhead, `stops` the exposure it alone gives a level card against the rig's.

    `haze` is the optical depth of dust and mist straight up: 0.02 on a high mountain, 0.15 on a summer day, 0.45 over a city. `altitude` is meters above the sea.
    A host draws it for a level card of one watt per square meter.
    """

    file: ClassVar[None] = None
    level: ClassVar[float] = 1.0
    sun: Angle = Angle(elevation=math.pi / 4.0)
    haze: Haze = CLEAR_HAZE
    altitude: Finite = 0.0
    color: Rgb = (1.0, 1.0, 1.0)
    stops: Finite = 0.0

    @property
    def directions(self) -> tuple[tuple[float, float, float], ...]:
        """Way to its sun."""
        return (self.sun.direction,)

    @property
    def light(self) -> NDArray[numpy.float64]:
        """Lux by primary of linear Rec.709, of the sun on a card facing it and of the sky alone on a level one, as rows."""
        depth = _DAYLIGHT["clear"] + self.haze - _DAYLIGHT["thinning"] * self.altitude
        across, down = (numpy.array([numpy.interp(at, knots, hat) for hat in numpy.eye(knots.size)]) for at, knots in ((self.sun.elevation, _ELEVATIONS), (depth, _DEPTHS)))
        return numpy.exp(numpy.einsum("i,j,ijkl->kl", across, down, _LIGHT))

    @property
    def haze_share(self) -> float:
        """Share of its level light that haze scatters, molecules giving the rest."""
        return self.haze / (self.haze + 0.084)

    def haze_light[V: Elementwise, B](self, toward: V, rise: V, ns: Namespace[V, B], /) -> V:
        """Returns the light haze sends from a direction for each unit it puts on a level card.

        Args:
            toward: Cosine of the angle between the direction and the sun.
            rise: Sine of the height, above zero.
            ns: Namespace of the values, numpy or that of a node graph.
        """
        rises, height = PLACES[:, None], self.sun.elevation
        sides = math.sin(height) * rises + math.cos(height) * numpy.sqrt(1.0 - rises**2) * numpy.cos(PLACES * math.pi)
        return _scattered(toward, rise, ns) / (2.0 * math.pi * float((SHARES * PLACES) @ _scattered(sides, rises, ARRAYS) @ SHARES))


class PhotographedSky(Case, frozen=True, kw_only=True):
    """Panorama of a sky with its surroundings, `stops` the exposure it alone gives a level card against the rig's.

    `azimuth` is where its brightest light, a sun or a glow, stands around the target, and `bearing` where that light stands in the picture, from its middle toward its right.
    `white_balance` is the temperature the picture was developed at. Light above `brightest`, in the picture's own units, is cut there, as a sun a lamp stands for.
    `level` is what the rest puts on a level card in those units, read from the file when a rig that leaves it out is placed.
    """

    file: str
    azimuth: Bearing = 0.0
    bearing: Bearing = 0.0
    white_balance: Positive | None = None
    brightest: Positive | None = None
    level: Positive | None = None
    projection: Projection = Equirectangular()
    color: Rgb = (1.0, 1.0, 1.0)
    stops: Finite = 0.0

    @property
    def directions(self) -> tuple[tuple[float, float, float], ...]:
        """Way to its brightest light, along the horizon."""
        return (Angle(azimuth=self.azimuth).direction,)

    @property
    def turn(self) -> float:
        """Angle the picture is turned by toward the camera's right, its middle away from the camera at zero."""
        return self.azimuth + self.bearing - math.pi

    @property
    def balance(self) -> NDArray[numpy.float64]:
        """Factors of red, green and blue that give white back the color of daylight at the temperature the picture was developed at."""
        white = numpy.ones(3) if self.white_balance is None else BT709_XYZ_TO_RGB @ WhitePoint(temperature=self.white_balance, duv=0.0032).xyz
        return numpy.asarray(white / white[1], dtype=numpy.float64)

    def picture(self, config: PyOpenColorIO.Config, /) -> "Outcome[SkyPicture]":
        """Reads its light by direction, shrunk to 2,048 pixels across, which keeps a sun whole."""

        def seen(plane: NDArray[numpy.float32], weights: NDArray[numpy.float64]) -> SkyPicture:
            (rows, columns), values = plane.shape[:2], numpy.nan_to_num(plane[..., :3].astype(numpy.float64), posinf=float(numpy.finfo(numpy.float16).max))
            across, up = numpy.meshgrid((numpy.arange(columns) + 0.5) / columns, (rows - numpy.arange(rows) - 0.5) / rows)
            *ray, held = self.projection.to_ray((across, up, numpy.ones_like(across)), ARRAYS)
            rays = numpy.stack(ray, axis=-1)
            down, beside = numpy.gradient(rays, axis=(0, 1))
            solid = numpy.linalg.norm(numpy.cross(beside, down), axis=-1) * held * (rays[..., 1] > 0.0)
            return SkyPicture(rays=rays, light=numpy.maximum(values, 0.0), solid=solid, weights=weights * self.balance)

        plane = read_file(Path(self.file), config).bind(
            lambda file: (
                space_processor(config, file.colorspace, PyOpenColorIO.ROLE_SCENE_LINEAR)
                .map(lambda cpu: file.transformed(cpu, PyOpenColorIO.ROLE_SCENE_LINEAR).rgba())
                .bind(lambda pixels: fitted(pixels, (2048, 2048), filtername="box"))
            )
        )
        return combined(plane, luma(config)).map(seen)


type Sky = OvercastSky | ClearSky | PhotographedSky


class SkyPicture(ArrayRecord, frozen=True, kw_only=True, eq=False):
    """Light of a photographed sky by pixel: rays to the right, up and back from its middle, light, solid angle above the horizon, and what each primary weighs in luminance.

    Angles count from the middle of the picture toward its right and from the horizon up.
    """

    rays: NDArray[numpy.float64]
    light: NDArray[numpy.float64]
    solid: NDArray[numpy.float64]
    weights: NDArray[numpy.float64]

    @property
    def glow(self) -> Angle:
        """Way to the middle of its light."""
        return _way(self._middle(self.light @ self.weights))

    def level(self, brightest: float | None) -> float:
        """Returns the light it puts on a level card with nothing brighter than a limit."""
        return float((numpy.minimum(self.light, math.inf if brightest is None else brightest) @ self.weights * self.solid * self.rays[..., 1]).sum())

    def sun(self, contrast: float) -> Option[tuple[Angle, NDArray[numpy.float64], float]]:
        """Finds a sun that outshines the sky beside it by a contrast: the way to it, its light by primary on a card facing it, and the brightest primary beside it."""
        luminance = self.light @ self.weights

        def centered(toward: NDArray[numpy.float64], degrees: float) -> NDArray[numpy.float64]:
            return self._middle(luminance * (self.rays @ toward > math.cos(math.radians(degrees))))

        toward = reduce(centered, (0.8, 0.8, 0.8), self.rays.reshape(-1, 3)[(luminance * (self.solid > 0.0)).argmax()])
        apart = numpy.where(self.solid > 0.0, numpy.arccos(numpy.clip(self.rays @ toward, -1.0, 1.0)), math.pi)
        disc, ring = apart < math.radians(1.2), numpy.abs(apart - math.radians(1.6)) <= math.radians(0.4)
        beside = numpy.median(self.light[ring], axis=0) if ring.any() else numpy.zeros(3)
        found = _way(toward), numpy.asarray(self.solid[disc] @ (self.light[disc] - beside), dtype=numpy.float64), float(beside.max())
        return Some(found).filter(lambda _: float(luminance[disc].max(initial=0.0)) > contrast * float(beside @ self.weights))

    def _middle(self, luminance: NDArray[numpy.float64], /) -> NDArray[numpy.float64]:
        pull = numpy.einsum("ij,ijk->k", luminance * self.solid, self.rays)
        return numpy.asarray(pull / (float(numpy.linalg.norm(pull)) or 1.0), dtype=numpy.float64)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _way(ray: NDArray[numpy.float64], /) -> Angle:
    right, up, back = ray.tolist()
    return Angle(azimuth=math.atan2(right, -back), elevation=math.atan2(up, math.hypot(right, back)))


def _scattered[V: Elementwise, B](toward: V, rise: V, ns: Namespace[V, B], /) -> V:
    """Returns light by direction through both lobes haze scatters into, longer toward the horizon as the way through it is."""

    def lobe(share: float, anisotropy: float) -> V:
        apart = (1.0 + anisotropy**2) - 2.0 * anisotropy * toward
        return share * (1.0 - anisotropy**2) / (apart * ns.sqrt(apart))

    return (lobe(0.964, 0.5) + lobe(0.036, 0.955)) / (rise + 0.36)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CLEAR_HAZE", "ClearSky", "Haze", "OvercastSky", "PhotographedSky", "Projection", "Sky", "SkyPicture"]
