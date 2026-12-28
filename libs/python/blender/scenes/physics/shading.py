"""The material solved smoke and fire are seen in: how much light a kilogram of smoke takes and sends on, and what hot soot and burning gas give."""

from collections.abc import Mapping
from functools import cache, partial
import math
from typing import Final

import bpy
from expression import Ok
import numpy
from numpy.typing import NDArray
import PyOpenColorIO
from scipy import constants

from rasm.bindings.values import Records
from rasm.nodes.expressions.values import combine_xyz, elementwise, Expr, vector_math
from rasm.nodes.expressions.values import math as computed
from rasm.nodes.geometry.fields import shader_attribute
from rasm.physics.grids import GRIDS
from rasm.physics.settings import FluidFuel, SmokeLook
from rasm.rasters.color.colorimetry import observer
from rasm.rasters.color.processors import rgb
from rasm.records.faults import Outcome
from rasm.visual_effects.library import EffectLibrary

# --- [VALUES] ---------------------------------------------------------------------------

_WAVELENGTHS: Final = (0.6114, 0.5491, 0.4642)
_MEASURED_AT: Final = 0.55
_DARKEST: Final = 1.0e-4
_GLOWS: Final = (800.0, 2600.0)

# --- [OPERATIONS] -----------------------------------------------------------------------


def smoke_volume(look: SmokeLook, fuel: FluidFuel | None, /, *, dyed: bool, density: float, brightness: float, scale: float) -> Outcome[Expr]:
    """Builds the volume of solved smoke, whose files hold kilograms in a cubic meter, kelvin, and kilograms of fuel burned in a second.

    Args:
        look: What the smoke is made of.
        fuel: What burns, `None` where nothing does.
        dyed: Whether the files hold a color.
        density: Thickness against the true one.
        brightness: Light of the fire against the true one.
        scale: Meters of a unit of the scene.

    Returns:
        Shader of the volume, or a fault for an install without the listing of the looks.
    """
    config = PyOpenColorIO.GetCurrentConfig()

    def built(records: Records) -> Outcome[Expr]:
        medium = records.listing.descriptions["effect_volume"].presets[look.name.lower()].values
        read = partial(_number, medium)
        taken = read("medium.smoke.extinction") * numpy.power(_MEASURED_AT / numpy.asarray(_WAVELENGTHS), read("medium.smoke.exponent"))
        albedo, share = _lanes(medium, "medium.smoke.albedo"), read("medium.phase.share")
        asymmetry = (1.0 - share) * read("medium.phase.first.asymmetry") + share * read("medium.phase.second.asymmetry")
        smoke = shader_attribute(GRIDS["smoke"]) * (density * scale)
        tint = shader_attribute(GRIDS["color"], bpy.types.NodeSocketVector) if dyed else combine_xyz(*_lanes(medium, "tint").tolist())
        extinction = vector_math("SCALE", _vector(taken), smoke)
        if read("dyeing") > 0.0:
            stained = vector_math("MULTIPLY", extinction, _absorbing(tint))
            scattering = vector_math("MULTIPLY", stained, _vector(albedo))
            absorption = vector_math("SUBTRACT", stained, scattering)
        else:
            scattering = vector_math("MULTIPLY", extinction, vector_math("MULTIPLY", tint, _vector(albedo)))
            absorption = vector_math("SUBTRACT", extinction, scattering)
        inputs = (("Absorption Coefficients", absorption), ("Scatter Coefficients", scattering), ("Anisotropy", asymmetry))
        shown = (
            Ok(())
            if fuel is None
            else _burning(records, fuel, config).map(lambda light: (("Emission Coefficients", vector_math("SCALE", vector_math("ADD", _glow(absorption), light * scale), brightness)),))
        )
        return shown.map(
            lambda light: Expr(kind=bpy.types.ShaderNodeVolumeCoefficients, inputs=(*inputs, *light), members={"phase": "HENYEY_GREENSTEIN"}, socket="Volume", socket_type=bpy.types.NodeSocketShader)
        )

    return Records.read(EffectLibrary.shipped).bind(built)


# --- [FIRE]


def _glow(absorption: Expr, /) -> Expr:
    """Light hot soot gives, which is what it takes times that of a black body as hot, in the watts Blender's lights are stated in."""
    kelvin = shader_attribute(GRIDS["temperature"])
    constant, *slopes = glow_curve()
    warmth = computed("MAXIMUM", kelvin, 1.0)
    power = sum((slope / warmth**order for order, slope in enumerate(slopes, 1)), start=computed("ADD", constant, 0.0))
    color = Expr(kind=bpy.types.ShaderNodeBlackbody, inputs=(("Temperature", kelvin),), socket="Color", socket_type=bpy.types.NodeSocketColor)
    seen = computed("EXPONENT", power) * (kelvin > _GLOWS[0])
    return vector_math("SCALE", vector_math("MULTIPLY", absorption, color), seen)


@cache
def glow_curve() -> tuple[float, ...]:
    """Fits the logarithm of the light a black body gives, in watts for a square meter and steradian at the wavelength the eye sees best, as Blender's lights take them.

    Returns:
        Shares of one, of the inverse of its kelvin and of that squared, which give the light within a hundredth of it.
    """
    kelvin, rows = numpy.linspace(*_GLOWS, 91), observer()
    meters = rows[:, 0] * 1e-9
    emitted = 2.0 * constants.h * constants.c**2 / meters**5 / numpy.expm1(constants.h * constants.c / (constants.k * numpy.outer(kelvin, meters)))
    seen = numpy.trapezoid(emitted * rows[:, 2], meters, axis=1)
    terms = numpy.column_stack([(_GLOWS[0] / kelvin) ** order for order in range(3)])
    fitted = numpy.linalg.lstsq(terms, numpy.log(seen), rcond=None)[0]
    return tuple((fitted * _GLOWS[0] ** numpy.arange(3)).tolist())


def _burning(records: Records, fuel: FluidFuel, config: PyOpenColorIO.Config, /) -> Outcome[Expr]:
    """Light of the burning gas itself, by the bands its atoms and molecules shine in, to all sides alike."""
    stated = records.listing.descriptions["effect_fire"].presets[fuel.light].values
    read, rows = partial(_number, stated), observer()
    micrometers = rows[:, 0] * 1e-3
    bands = {path.partition(".")[0] for path in stated if path.startswith("bands[")}

    def seen(band: str) -> NDArray[numpy.float64]:
        spread = max(read(f"{band}.spread"), 1e-3)
        shape = numpy.exp(-0.5 * ((micrometers - read(f"{band}.center")) / spread) ** 2) / (spread * math.sqrt(math.tau))
        return numpy.asarray(read(f"{band}.energy") * numpy.trapezoid(shape[:, None] * rows[:, 1:], micrometers, axis=0), dtype=numpy.float64)

    light = numpy.sum([seen(band) for band in sorted(bands)], axis=0) / (4.0 * math.pi)
    return rgb(config, PyOpenColorIO.ROLE_SCENE_LINEAR, light).map(lambda color: vector_math("SCALE", _vector(color.clip(0.0)), shader_attribute(GRIDS["burning"])))


# --- [NUMBERS]


def _absorbing(tint: Expr, /) -> Expr:
    """What a dye takes of each color so that its own is left after one length."""
    channels = (elementwise("MULTIPLY", computed("LOGARITHM", computed("MAXIMUM", tint[axis], _DARKEST), math.e), -1.0) for axis in ("X", "Y", "Z"))
    return combine_xyz(*channels)


def _number(values: Mapping[str, tuple[float | None, ...]], path: str, /) -> float:
    """Reads one number of a look, 0 where it states none."""
    return float(values.get(path, (0.0,))[0] or 0.0)


def _lanes(values: Mapping[str, tuple[float | None, ...]], path: str, /) -> NDArray[numpy.float64]:
    return numpy.asarray([lane or 0.0 for lane in values.get(path, (0.0, 0.0, 0.0))], dtype=numpy.float64)


def _vector(values: NDArray[numpy.float64], /) -> tuple[float, float, float]:
    red, green, blue = map(float, values)
    return red, green, blue


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["glow_curve", "smoke_volume"]
