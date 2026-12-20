"""Fixed and image-matched lighting layouts."""

from functools import partial
import math
from typing import Annotated

from expression import option
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.lighting.rigs.emitters import AmbientLight, Diameter, Disk, Emitter, Light, LightRole
from rasm.rasters.analysis.lighting import LightingReading
from rasm.rasters.analysis.metering import Samples
from rasm.rasters.color.colorimetry import Rgb
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Case, Finite, NonNegative

# --- [TYPES] ---------------------------------------------------------------------------

type Layout = Arranged | Matched


# --- [MODELS] --------------------------------------------------------------------------


class Arranged(Case, frozen=True, kw_only=True):
    """Lights and world light as stated."""

    lights: tuple[Light, ...] = (Light(),)
    ambient: AmbientLight | None = None


class Matched(Case, frozen=True, kw_only=True):
    """Lights derived from reference reading."""

    count: Annotated[int, msgspec.Meta(ge=1, le=8)] = 3
    key: Emitter = Disk()
    softness: NonNegative = 1.0
    fill_size: Diameter = math.radians(44.0)
    fill: Finite | None = None
    rim: Finite | None = 0.0
    ambient: Finite | None = 0.0
    tint: Rgb = (1.0, 1.0, 1.0)

    def arranged(self, reading: LightingReading) -> Outcome[Arranged]:
        """Derives key, fill, rim, accent, and world lights up to count."""

        def peak(color: NDArray[numpy.float64]) -> float:
            return max(float(color.max()), Samples.floor)

        def filtered(color: NDArray[numpy.float64]) -> tuple[float, float, float]:
            values = color * self.tint / peak(color)
            return values.item(0), values.item(1), values.item(2)

        @catch(exception=FloatingPointError)
        @numpy.errstate(over="raise", divide="raise", invalid="raise")
        def lit() -> Arranged:
            hardness = reading.hardness
            if hardness <= 0.0:
                return Arranged(lights=(), ambient=AmbientLight(color=filtered(reading.key)))
            azimuth, elevation = (component * math.pi / 2.0 for component in reading.direction)
            contrast = max(0.0, reading.contrast)
            scale = max(hardness, contrast)
            size = 2.0 * math.atan2(self.softness * (contrast / scale), hardness / scale)
            key_stops = math.log2(peak(reading.key))
            key = Light(emitter=self.key, azimuth=azimuth, elevation=elevation, size=size, color=filtered(reading.key))
            fill = Light(role=LightRole.FILL, azimuth=-azimuth, stops=self.fill if self.fill is not None else -reading.contrast, size=self.fill_size, color=filtered(reading.fill))
            rim = option.of_optional(self.rim).bind(
                lambda offset: reading.rim.map2(
                    lambda color, backlight: Light(
                        role=LightRole.RIM, azimuth=math.remainder(azimuth + math.pi, math.tau), elevation=elevation, stops=backlight + offset, size=size, color=filtered(color)
                    ),
                    reading.backlight,
                )
            )
            accents = (
                Light(
                    role=LightRole.ACCENT,
                    azimuth=(2.0 * swatch.position[0] - 1.0) * math.pi / 2.0,
                    elevation=(2.0 * swatch.position[1] - 1.0) * math.pi / 2.0,
                    stops=math.log2(peak(swatch.color)) - key_stops,
                    size=size,
                    color=filtered(swatch.color),
                )
                for swatch in reading.palette[1:]
            )
            return Arranged(
                lights=(key, fill, *rim.to_list(), *accents)[: self.count],
                ambient=option.of_optional(self.ambient).map(lambda offset: AmbientLight(color=filtered(reading.ambient), stops=math.log2(peak(reading.ambient)) - key_stops + offset)).to_optional(),
            )

        return lit().map_error(partial(Fault.of, Reason.FAILED, reading))


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["Arranged", "Layout", "Matched"]
