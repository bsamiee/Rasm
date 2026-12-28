"""Tone curves from scene light to display light, and the rendering primaries they run between."""

from abc import abstractmethod
from collections.abc import Callable
from math import e, log, log2, pi, tau
from typing import Annotated, override

import bpy
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.compositing.color.transforms import AXES, extreme, nonnegative, preserved, spanned
from rasm.nodes.expressions.conditions import where
from rasm.nodes.expressions.matrices import combine_matrix, invert_matrix, multiply_matrices, transform_direction
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, math, mix, positive, vector_math, vector_rotate
from rasm.nodes.groups.functions import node_group
from rasm.rasters.color.processors import GRAY, Stops
from rasm.records.fields import Unit

# --- [TYPES] ----------------------------------------------------------------------------

# --- [CURVES]


class ToneCurve(msgspec.Struct, frozen=True, kw_only=True):
    """Curve every rendering channel takes from scene light to display light."""

    @abstractmethod
    def response(self, level: Expr, /) -> Expr:
        """Display value of one channel."""

    def __call__(self, light: Expr, /) -> Expr:
        """Display light of three channels."""
        return combine_xyz(*(self.response(light[axis]) for axis in AXES))


class Sigmoid(ToneCurve, frozen=True, kw_only=True):
    """Log-logistic curve holding middle gray in place between black and display white."""

    contrast: Annotated[Input[float], msgspec.Meta(ge=0.1, le=10.0, description="Slope at middle gray", extra={"usual": (0.5, 3.0)})] = 1.5
    skew: Annotated[Input[float], msgspec.Meta(ge=-1.0, le=1.0, description="Contrast moved into shadows below 0 and highlights above 0")] = 0.0
    display_white: Annotated[Input[float], msgspec.Meta(ge=0.2, le=16.0, description="Display value bright light approaches, 1 at reference white")] = 1.0
    display_black: Annotated[Input[float], msgspec.Meta(ge=0.0, le=0.15, description="Display value of black")] = 0.000152

    @override
    def response(self, level: Expr, /) -> Expr:
        """Display value of one channel."""
        return sigmoid(level, self)


class PiecewisePower(ToneCurve, frozen=True, kw_only=True):
    """Hable's toe, straight and shoulder segments."""

    toe_strength: Annotated[Input[Unit], msgspec.Meta(description="Depth of the toe below the straight segment")] = 0.5
    toe_length: Annotated[Input[Unit], msgspec.Meta(description="Lower range the toe spans")] = 0.5
    shoulder_strength: Annotated[Input[float], msgspec.Meta(ge=0.0, le=16.0, description="Stops above white the shoulder keeps apart")] = 2.0
    shoulder_length: Annotated[Input[float], msgspec.Meta(ge=1e-5, le=1.0, description="Upper range the shoulder spans")] = 0.5
    shoulder_angle: Annotated[Input[Unit], msgspec.Meta(description="Overshoot of the shoulder past white")] = 1.0
    gamma: Annotated[Input[float], msgspec.Meta(ge=0.1, le=10.0, description="Power of the straight segment")] = 1.0

    @override
    def response(self, level: Expr, /) -> Expr:
        """Display value of one channel."""
        return piecewise_power(level, self)


class Logarithmic(ToneCurve, frozen=True, kw_only=True):
    """Drago's logarithm, its base rising from 2 in black to 10 at scene white."""

    bias: Annotated[Input[float], msgspec.Meta(ge=0.5, le=1.0, description="How early the base rises, lower for brighter shadows")] = 0.85
    display_white: Annotated[Input[float], msgspec.Meta(ge=0.2, le=16.0, description="Display value of scene white, 1 at reference white")] = 1.0
    white: Annotated[Input[Stops], msgspec.Meta(description="Scene white in stops from 1.0")] = log2(100.0)

    @override
    def response(self, level: Expr, /) -> Expr:
        """Display value of one channel."""
        return logarithm(level, self)


class Reinhard(ToneCurve, frozen=True, kw_only=True):
    """Reinhard's photographic curve with scene white reaching display white."""

    white: Annotated[Input[Stops], msgspec.Meta(description="Scene white in stops from 1.0, a straight line at 0")] = 4.0

    @override
    def response(self, level: Expr, /) -> Expr:
        """Display value of one channel."""
        return level / (level + 1.0) * (level / math("POWER", 2.0, self.white * 2.0) + 1.0)


class Hable(ToneCurve, frozen=True, kw_only=True):
    """Hable's curve from Uncharted 2, each segment under its own coefficient."""

    shoulder: Annotated[Input[float], msgspec.Meta(ge=0.001, le=0.5, description="Shoulder strength")] = 0.15
    strength: Annotated[Input[float], msgspec.Meta(ge=0.0, le=0.6, description="Straight segment strength")] = 0.5
    angle: Annotated[Input[float], msgspec.Meta(ge=0.0, le=0.3, description="Straight segment angle")] = 0.1
    toe: Annotated[Input[float], msgspec.Meta(ge=1e-6, le=0.9, description="Toe strength")] = 0.2
    toe_numerator: Annotated[Input[float], msgspec.Meta(ge=0.0001, le=0.05, description="Toe lift")] = 0.02
    toe_denominator: Annotated[Input[float], msgspec.Meta(ge=0.2, le=0.6, description="Toe depth")] = 0.3
    white: Annotated[Input[Stops], msgspec.Meta(description="Scene white in stops from 1.0", extra={"usual": (1.0, 6.0)})] = log2(11.2)

    @property
    def rise(self) -> tuple[Input[float], Input[float]]:
        """Slope and intercept left once the toe's offset is taken away, both zero where the coefficients cancel every tone."""
        return self.shoulder * (self.toe_denominator - self.toe_numerator), self.strength * (self.angle * self.toe_denominator - self.toe_numerator)

    @override
    def response(self, level: Expr, /) -> Expr:
        """Display value of one channel."""
        return hable(level, self)


class Neutral(msgspec.Struct, frozen=True, kw_only=True):
    """Khronos PBR Neutral, base colors kept as authored below the shoulder."""

    shoulder: Annotated[Input[float], msgspec.Meta(ge=0.1, le=0.99, description="Brightest value left as authored")] = 0.8
    desaturation: Annotated[Input[float], msgspec.Meta(ge=0.0, le=1.0, description="How fast highlights turn white")] = 0.15

    def rendered(self, color: Expr, /) -> Expr:
        """Display color of straight linear Rec.709, which the curve reads across channels."""
        light = positive(color)
        least = extreme("MINIMUM", light)
        reflected = where(least < 0.08, least - least * least * 6.25, 0.04)
        base = light - reflected
        peak, start = extreme("MAXIMUM", base), self.shoulder - 0.04
        room = 1.0 - start
        compressed = 1.0 - room * room / (peak + room - start)
        whitened = 1.0 - 1.0 / (math("MULTIPLY_ADD", self.desaturation, peak - compressed, 1.0))
        return where(peak < start, base, mix(whitened, vector_math("SCALE", base, compressed / peak), combine_xyz(compressed, compressed, compressed)))


# --- [RENDERING]


class RenderingPrimary(msgspec.Struct, frozen=True, kw_only=True):
    """Primary moved from the base gamut's own."""

    inset: Annotated[Input[float], msgspec.Meta(ge=0.0, le=0.99, description="Share of the way from the gamut edge to white")] = 0.0
    rotation: Annotated[Input[float], msgspec.Meta(ge=-0.999, le=0.999, description="Turn about white, as a share of the widest the gamut allows")] = 0.0


class Rendering(msgspec.Struct, frozen=True, kw_only=True):
    """Primaries a tone curve runs between, and the hue it keeps."""

    preserve_hue: Annotated[Input[Unit], msgspec.Meta(description="Share of the curve's hue twist undone")] = 1.0
    recover_purity: Annotated[Input[Unit], msgspec.Meta(description="Share of each inset undone after the curve")] = 0.0
    red: RenderingPrimary = RenderingPrimary()
    green: RenderingPrimary = RenderingPrimary()
    blue: RenderingPrimary = RenderingPrimary()

    def __call__(self, color: Expr, basis: NDArray[numpy.float64], curve: Callable[[Expr], Expr], /) -> Expr:
        """Runs a curve on the rendering channels of straight RGB, `basis` the RGB-to-XYZ matrix of the space that color is in."""
        entering, leaving = self.matrices(basis)
        channels = transform_direction(nonnegative(color), entering)
        return transform_direction(preserved(channels, curve(channels), positive(self.preserve_hue)), leaving)

    def matrices(self, basis: NDArray[numpy.float64], /) -> tuple[Expr, Expr]:
        """Transforms into the rendering primaries and back out of them."""
        normalized = basis / basis[1].sum()
        white_xyz = normalized.sum(axis=1)
        white = white_xyz[:2] / white_xyz.sum()
        offsets = (basis / basis.sum(axis=0))[:2].T - white
        edges = numpy.roll(offsets, -1, axis=0) - offsets
        spans = offsets[:, 0] * edges[:, 1] - offsets[:, 1] * edges[:, 0]
        normals = edges[:, ::-1] * (1.0, -1.0) / spans[:, None]
        angles = numpy.sort(numpy.arctan2(offsets[:, 1], offsets[:, 0]))
        limit = float((pi - numpy.diff(angles, append=angles[0] + tau).max()) * 0.5)
        planar = (float(white[0]), float(white[1]), 0.0)

        def moved(offset: NDArray[numpy.float64], primary: RenderingPrimary) -> tuple[Expr, Expr]:
            turned = vector_rotate((*map(float, offset), 0.0), primary.rotation * limit)
            first, second, third = (vector_math("DOT_PRODUCT", turned, (*map(float, normal), 0.0)) for normal in normals)
            edge = vector_math("MULTIPLY_ADD", turned, 1.0 / math("MAXIMUM", math("MAXIMUM", first, second), third), planar)
            return mix(1.0 - primary.inset, planar, edge), mix(1.0 - self.recover_purity * primary.inset, planar, edge)

        insets, outsets = zip(*map(moved, offsets, (self.red, self.green, self.blue)), strict=True)
        white_point = tuple(map(float, white_xyz))
        to_xyz, from_xyz = (combine_matrix({(row + 1, column + 1): float(cell) for (row, column), cell in numpy.ndenumerate(held)}) for held in (normalized, numpy.linalg.inv(normalized)))
        return multiply_matrices(from_xyz, spanned(insets, white_point)), multiply_matrices(invert_matrix(spanned(outsets, white_point)), to_xyz)


# --- [OPERATIONS] -----------------------------------------------------------------------


@node_group(bpy.types.CompositorNodeTree)
def sigmoid(level: Expr, curve: Sigmoid = Sigmoid()) -> Expr:
    """Log-logistic curve holding scene zero at display black and middle gray in place."""
    skewed = math("POWER", 0.2, curve.skew)
    inverse = 1.0 / skewed
    gray = math("POWER", GRAY / curve.display_white, inverse)
    relation = (1.0 - gray) / gray
    slope = curve.contrast * (1.0 - GRAY) / (skewed * (1.0 - gray))
    floor = math("POWER", curve.display_black / curve.display_white, inverse)
    root = (relation * floor / (1.0 - floor)) ** (1.0 / slope)
    fog = root * GRAY / (1.0 - root)
    lifted, middle = fog + positive(level), fog + GRAY
    scale = math("MAXIMUM", lifted, middle)
    rising = (lifted / scale) ** slope
    ratio = rising / math("MULTIPLY_ADD", relation, (middle / scale) ** slope, rising)
    return ratio**skewed * curve.display_white


@node_group(bpy.types.CompositorNodeTree)
def piecewise_power(level: Expr, curve: PiecewisePower = PiecewisePower()) -> Expr:
    """Hable's toe, straight and shoulder segments, normalized at their white point."""
    toe_end = math("POWER", curve.toe_length, 2.2) * 0.5
    toe_height = (1.0 - curve.toe_strength) * toe_end
    span = (1.0 - curve.shoulder_length) * (1.0 - toe_height)
    white = toe_end + (1.0 - toe_height) + (math("POWER", 2.0, curve.shoulder_strength) - 1.0)
    overshoot = curve.shoulder_angle * curve.shoulder_strength
    normalized, toe_x, shoulder_x = level / white, toe_end / white, (toe_end + span) / white
    line = math("MULTIPLY_ADD", white, normalized, toe_height - toe_end) ** curve.gamma
    toe_level, shoulder_level = (math("MAXIMUM", height**curve.gamma, 1e-5) for height in (toe_height, toe_height + span))
    toe_slope, shoulder_slope = (curve.gamma * white * height ** (1.0 - 1.0 / curve.gamma) for height in (toe_level, shoulder_level))
    ceiling = math("POWER", overshoot * 0.5 + 1.0, curve.gamma)
    toe = (normalized / toe_x) ** (toe_slope * toe_x / toe_level) * toe_level
    origin = overshoot * 2.0 + 1.0
    run, rise = origin - shoulder_x, ceiling - shoulder_level
    exponent = shoulder_slope * run / rise

    def shoulder(position: Expr | float) -> Expr:
        return ceiling - (positive(origin - position) / run) ** exponent * rise

    shaped = where(normalized < toe_x, toe, where(normalized < shoulder_x, line, shoulder(normalized)))
    return where(normalized > 0.0, shaped, 0.0) / shoulder(1.0)


@node_group(bpy.types.CompositorNodeTree)
def logarithm(level: Expr, curve: Logarithmic = Logarithmic()) -> Expr:
    """Drago's adaptive logarithm mapping scene white to display white."""
    white, clipped = math("POWER", 2.0, curve.white), positive(level)

    def natural(operand: Expr) -> Expr:
        lifted = operand + 1.0
        delta = lifted - 1.0
        return where(delta > 0.0, math("LOGARITHM", lifted, e) * (operand / delta), operand)

    base = math("MULTIPLY_ADD", (clipped / white) ** math("LOGARITHM", curve.bias, 0.5), 8.0, 2.0)
    return natural(clipped) / (natural(white) / log(10.0) * math("LOGARITHM", base, e)) * curve.display_white


@node_group(bpy.types.CompositorNodeTree)
def hable(level: Expr, curve: Hable = Hable()) -> Expr:
    """Hable's rational curve divided by its value at scene white."""
    slope, intercept = curve.rise

    def response(value: Expr) -> Expr:
        scale = math("MAXIMUM", value, 1.0)
        x, inverse = value / scale, 1.0 / scale
        return x * math("MULTIPLY_ADD", slope, x, intercept * inverse) / (x * math("MULTIPLY_ADD", curve.shoulder, x, curve.strength * inverse) + curve.toe * curve.toe_denominator * inverse * inverse)

    return response(level) / response(math("POWER", 2.0, curve.white))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Hable", "Logarithmic", "Neutral", "PiecewisePower", "Reinhard", "Rendering", "RenderingPrimary", "Sigmoid", "ToneCurve"]
