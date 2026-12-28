"""Sun and clear sky by the height of the sun."""

import math
from typing import Annotated, Final

import msgspec
import numpy

from rasm.lighting_design.rigs.emitters import AmbientLight, Angle, Light, Sun
from rasm.lighting_design.rigs.placement import Rig
from rasm.rasters.color.colorimetry import BT709_RGB_TO_XYZ, Rgb

# --- [VALUES] ---------------------------------------------------------------------------

SKY_COLOR: Final[Rgb] = (0.625, 1.0, 1.61)
WHITE_AIR_MASS: Final = 1.74

# --- [TYPES] ----------------------------------------------------------------------------

type SunHeight = Annotated[float, msgspec.Meta(gt=0.0, le=math.pi / 2.0)]

# --- [OPERATIONS] -----------------------------------------------------------------------


def daylight(elevation: SunHeight, /, *, azimuth: float = 0.0, haze: float = 0.0) -> Rig:
    """Returns the rig of a sun at a height with the clear sky that comes with it, metered on level ground.

    The sun brings `127.5 exp(-0.21 m) sin h` klx to level ground through an air mass `m`, and the sky `0.8 + 15.5 sqrt(sin h)` klx,
    so the sky outshines a low sun. Through more air the sun loses blue and gains red, near white above 35 degrees.

    Args:
        elevation: Height of the sun above the horizon in radians.
        azimuth: Its angle from the camera's side toward the camera's right.
        haze: Stops of light the sky has over a clear one.
    """
    height = math.sin(elevation)
    air = 1.0 / (height + 0.50572 * (math.degrees(elevation) + 6.07995) ** -1.6364)
    sun, sky = 127_500.0 * math.exp(-0.21 * air) * height, (800.0 + 15_500.0 * math.sqrt(height)) * math.exp2(haze)
    path = max(air - WHITE_AIR_MASS, 0.0)
    lamp = Light(emitter=Sun(), azimuth=azimuth, elevation=elevation, size=math.radians(0.53), stops=math.log2(sun / (sun + sky)), color=_even((math.exp(0.0495 * path), 1.0, math.exp(-0.15 * path))))
    return Rig(illuminance=sun + sky, meter=Angle(elevation=math.pi / 2.0), color_strength=1.0, lights=(lamp,), ambient=AmbientLight(color=_even(SKY_COLOR), stops=math.log2(sky / (sun + sky))))


def _even(color: Rgb, /) -> Rgb:
    """Scales a color to the luminance of white, so it changes no lux."""
    luminance = float(numpy.asarray(color) @ numpy.asarray(BT709_RGB_TO_XYZ)[1])
    return color[0] / luminance, color[1] / luminance, color[2] / luminance


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["daylight"]
