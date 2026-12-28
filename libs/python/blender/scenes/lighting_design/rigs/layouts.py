"""Rigs read from a reference picture."""

from functools import partial
from itertools import chain, islice
import math
from typing import Final

from expression import option
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.lighting_design.rigs.emitters import AmbientLight, AngularSize, Area, Emitter, Light, LightRole
from rasm.lighting_design.rigs.placement import Rig
from rasm.rasters.analysis.lighting import LightingReading
from rasm.rasters.analysis.metering import Samples
from rasm.rasters.color.colorimetry import Rgb
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Count, Finite, NonNegative
from rasm.records.structs import Case

# --- [VALUES] ---------------------------------------------------------------------------

SUN_DIAMETER: Final = math.radians(0.533)

# --- [TYPES] ----------------------------------------------------------------------------


class Matched(Case, frozen=True, kw_only=True):
    """Rig whose key, fill, rim, accents and sky follow the light in a picture, up to `count` lamps.

    `fill`, `rim` and `ambient` are stops. A fill of `None` keeps the picture's contrast, and a rim or ambient of `None` leaves that light out.
    """

    rig: Rig = Rig()
    count: Count = 3
    key: Emitter = Area()
    softness: NonNegative = 1.0
    fill_size: AngularSize = math.radians(44.0)
    fill: Finite | None = None
    rim: Finite | None = 0.0
    ambient: Finite | None = 0.0
    tint: Rgb = (1.0, 1.0, 1.0)

    def arranged(self, reading: LightingReading) -> Outcome[Rig]:
        """Returns the rig with the lamps and sky a reading of the picture gives, a softer key where its shadows are softer."""

        def peak(color: NDArray[numpy.float64]) -> float:
            return max(float(color.max()), Samples.floor)

        def filtered(color: NDArray[numpy.float64]) -> Rgb:
            values = color / peak(color) * self.tint
            return values.item(0), values.item(1), values.item(2)

        @catch(exception=FloatingPointError)
        @numpy.errstate(over="raise", divide="raise", invalid="raise")
        def lit() -> Rig:
            hardness = reading.hardness
            if hardness <= 0.0:
                return msgspec.structs.replace(self.rig, lights=(), ambient=AmbientLight(color=filtered(reading.key)))
            azimuth, elevation = (component * math.pi / 2.0 for component in reading.direction)
            size = max(2.0 * math.atan2(self.softness * max(0.0, reading.contrast), hardness), SUN_DIAMETER)
            level = math.log2(peak(reading.key))
            key = Light(emitter=self.key, azimuth=azimuth, elevation=elevation, size=size, color=filtered(reading.key))
            fill = Light(role=LightRole.FILL, azimuth=-azimuth, stops=-reading.contrast if self.fill is None else self.fill, size=self.fill_size, color=filtered(reading.fill))
            rim = option.of_optional(self.rim).bind(
                lambda offset: reading.rim.map2(
                    lambda color, backlight: Light(role=LightRole.RIM, azimuth=key.turned(math.pi).azimuth, elevation=elevation, stops=backlight + offset, size=size, color=filtered(color)),
                    reading.backlight,
                )
            )
            accents = (
                Light(
                    role=LightRole.ACCENT,
                    azimuth=(2.0 * swatch.position[0] - 1.0) * math.pi / 2.0,
                    elevation=(2.0 * swatch.position[1] - 1.0) * math.pi / 2.0,
                    stops=math.log2(peak(swatch.color)) - level,
                    size=size,
                    color=filtered(swatch.color),
                )
                for swatch in reading.palette[1:]
            )
            return msgspec.structs.replace(
                self.rig,
                lights=tuple(islice(chain((key, fill), rim.to_list(), accents), self.count)),
                ambient=option.of_optional(self.ambient).map(lambda offset: AmbientLight(color=filtered(reading.ambient), stops=math.log2(peak(reading.ambient)) - level + offset)).to_optional(),
            )

        return lit().map_error(partial(Fault.of, Reason.FAILED, reading))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Matched"]
