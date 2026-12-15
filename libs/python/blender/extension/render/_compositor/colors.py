"""Compositor color graph operations: colorspace conversion, straight-color scopes and alpha forms, OCIO coordinate groups, chromaticity matrices, channel ordering, and luma-chroma planes."""

from collections.abc import Callable
from functools import cache, partial
from math import log
from typing import Final, Literal

import bpy
from expression import Ok, option, Some
import PyOpenColorIO

from rasm.imaging.color.processors import lin_to_log, luma
from rasm.records import Fault, Outcome, paired, Reason

from ...data._lifecycle.identity import Key
from ...nodes import functions
from ...nodes._graphs import Component, composed, equal, Expr, group_input, inverted, math, matrix, mixed, rgba, Term, transform, transformed, vector, where, xyz
from ...nodes._interfaces import Interface, Socket
from ...nodes.changes import NodeGroup

# --- [CONSTANTS] ------------------------------------------------------------------------

COLOR_INPUT: Final = Socket(key="image", kind=bpy.types.NodeSocketColor)
COLOR_RESULT: Final = Socket(key="result", name="Image", kind=bpy.types.NodeSocketColor)
AXES: Final[tuple[Component, Component, Component]] = ("X", "Y", "Z")

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SPACES]


def space_item(config: PyOpenColorIO.Config, name: str) -> Outcome[str]:
    """Returns conversion-node item of a role or colorspace."""
    return (
        Ok(name)
        if name == PyOpenColorIO.ROLE_SCENE_LINEAR
        else option.of_optional(config.getColorSpace(name)).map(PyOpenColorIO.ColorSpace.getName).to_result_with(partial(Fault.of, Reason.ABSENT, config.getName(), member=name))
    )


def converted_color(key: Key, config: PyOpenColorIO.Config, source: str, target: str, entering: Term) -> Outcome[Expr]:
    """Converts straight RGB between colorspaces, scene-linear role resolved live."""
    return paired(space_item(config, source), space_item(config, target)).map(
        lambda pair: Expr(
            kind=bpy.types.CompositorNodeConvertColorSpace,
            inputs=(("Image", entering),),
            members={"from_color_space": pair[0], "to_color_space": pair[1]},
            socket="Image",
            socket_type=bpy.types.NodeSocketColor,
        ).keyed(key)
    )


def pointwise_color(key: Key, entering: Expr, operation: Callable[[Expr], Outcome[Expr]]) -> Outcome[Expr]:
    """Applies straight-color graph to associated RGB, zero alpha keeping transformed RGB."""
    alpha = entering["Alpha"]

    def associated(adjusted: Expr) -> Expr:
        restored = with_alpha(adjusted, alpha)
        return where(equal(alpha, 0.0), restored, Expr(kind=bpy.types.CompositorNodePremulKey, inputs=(("Image", restored),), socket="Image", socket_type=bpy.types.NodeSocketColor)).keyed(key)

    return operation(straight(entering)).map(associated)


def straight(image: Term) -> Expr:
    """Divides associated color by its alpha through Alpha Convert."""
    return Expr(kind=bpy.types.CompositorNodePremulKey, inputs=(("Image", image), ("Type", "To Straight")), socket="Image", socket_type=bpy.types.NodeSocketColor)


def with_alpha(image: Term, alpha: Term, *, masked: bool = False) -> Expr:
    """Sets an image's alpha through Set Alpha, replacing it, or scaling every channel by it where `masked`."""
    return Expr(
        kind=bpy.types.CompositorNodeSetAlpha, inputs=(("Image", image), ("Alpha", alpha), ("Type", "Apply Mask" if masked else "Replace Alpha")), socket="Image", socket_type=bpy.types.NodeSocketColor
    )


# --- [COORDINATES]


def _converter(key: Key, name: str, body: Callable[[Expr, Expr, Expr], tuple[Expr, Expr, Expr]]) -> Outcome[NodeGroup]:
    """Converts RGB channels and passes alpha unchanged."""
    image = group_input(COLOR_INPUT.key, bpy.types.NodeSocketColor)
    rgb = body(image["Red"], image["Green"], image["Blue"])
    return functions.built(key, Interface(inputs=(COLOR_INPUT,), outputs=(COLOR_RESULT,)), {COLOR_RESULT.key: rgba(*rgb, image["Alpha"])}, bpy.types.CompositorNodeTree, name=Some(name))


def logarithmic(direction: PyOpenColorIO.TransformDirection, image: Term) -> Outcome[Expr]:
    """Places OCIO channel stop coordinates of an image, the LogCamera encoding forward and its decoding inverse."""
    return _logarithmic(direction).map(lambda group: functions.placed(group, {COLOR_INPUT.key: image}, COLOR_RESULT.key))


def hsy(config: PyOpenColorIO.Config, direction: PyOpenColorIO.TransformDirection, image: Term) -> Outcome[Expr]:
    """Places OCIO linear HSY coordinates of an image over the configuration's scene-linear luma weights, the inverse direction returning RGB."""
    grouped = luma(config).bind(lambda weights: _hsy(direction, tuple(map(float, weights))))
    return grouped.map(lambda group: functions.placed(group, {COLOR_INPUT.key: image}, COLOR_RESULT.key))


@cache
def _logarithmic(direction: PyOpenColorIO.TransformDirection) -> Outcome[NodeGroup]:
    """Builds OCIO channel stop coordinates from LogCamera parameters, the tangent at the break standing in for an unset linear slope as OCIO does."""
    transform = lin_to_log()
    base, forward = transform.getBase(), direction == PyOpenColorIO.TRANSFORM_DIR_FORWARD
    log_slope, log_offset, lin_slope, lin_offset, lin_break = (
        transform.getLogSideSlopeValue(),
        transform.getLogSideOffsetValue(),
        transform.getLinSideSlopeValue(),
        transform.getLinSideOffsetValue(),
        transform.getLinSideBreakValue(),
    )
    argument = tuple(slope * point + offset for slope, point, offset in zip(lin_slope, lin_break, lin_offset))
    log_break = tuple(side * log(value, base) + shift for side, value, shift in zip(log_slope, argument, log_offset))
    # OCIO uses the tangent at the break when the transform leaves the linear slope unset.
    linear_slope = transform.getLinearSlopeValue() if transform.isLinearSlopeValueSet() else tuple(side * slope / (value * log(base)) for side, slope, value in zip(log_slope, lin_slope, argument))
    linear_offset = tuple(held - slope * point for held, slope, point in zip(log_break, linear_slope, lin_break))

    def encoded(value: Expr, at: int) -> Expr:
        logged = math("MULTIPLY_ADD", math("LOGARITHM", math("MULTIPLY_ADD", value, lin_slope[at], lin_offset[at]), base), log_slope[at], log_offset[at])
        return where(value < lin_break[at], math("MULTIPLY_ADD", value, linear_slope[at], linear_offset[at]), logged)

    def decoded(value: Expr, at: int) -> Expr:
        powered = math("POWER", base, math("MULTIPLY_ADD", value, 1.0 / log_slope[at], -log_offset[at] / log_slope[at]))
        linear = math("MULTIPLY_ADD", value, 1.0 / linear_slope[at], -linear_offset[at] / linear_slope[at])
        return where(value < log_break[at], linear, math("MULTIPLY_ADD", powered, 1.0 / lin_slope[at], -lin_offset[at] / lin_slope[at]))

    key, title, channel = ("lin_to_log", "Lin to Log", encoded) if forward else ("log_to_lin", "Log to Lin", decoded)
    return _converter(key, title, lambda red, green, blue: (channel(red, 0), channel(green, 1), channel(blue, 2)))


@cache
def _hsy(direction: PyOpenColorIO.TransformDirection, weights: tuple[float, ...]) -> Outcome[NodeGroup]:
    """HSY group of one direction and luma weight triple."""
    low_luma, high_luma, low_gain, bias, chroma_gain = 0.001, 0.01, 5.0, 0.15, 1.4
    forward = direction == PyOpenColorIO.TRANSFORM_DIR_FORWARD

    def luminance(values: tuple[Expr, Expr, Expr]) -> Expr:
        red, green, blue = (value * weight for value, weight in zip(values, weights))
        return red + green + blue

    def lit(level: Expr) -> Expr:
        return math("MULTIPLY_ADD", level, 1.0 / (high_luma - low_luma), -low_luma / (high_luma - low_luma), clamp=True)

    def converted(first: Expr, second: Expr, third: Expr) -> tuple[Expr, Expr, Expr]:
        channels = first, second, third
        level = luminance(channels)
        distance = abs(first - level) + abs(second - level) + abs(third - level)
        high = math("MAXIMUM", first, math("MAXIMUM", second, third))
        low = math("MINIMUM", first, math("MINIMUM", second, third))
        delta = high - low
        sectors = tuple((channels[(index + 1) % 3] - channels[(index + 2) % 3]) / delta + float(2 * index + 1) for index in range(3))
        hue = where(low < high, where(first < high, where(second < high, sectors[2], sectors[1]), sectors[0]), 0.0) / 6.0
        high_saturation = distance / math("MAXIMUM", math("MULTIPLY_ADD", distance, 0.07, 1e-6), first + second + third + bias)
        return hue, mixed(lit(level), distance * low_gain, high_saturation) * chroma_gain, level

    def inverted(hue: Expr, saturation: Expr, level: Expr) -> tuple[Expr, Expr, Expr]:
        sector = math("FRACT", math("MULTIPLY_ADD", level < 0.0, 0.5, hue) - 1.0 / 6.0) * 6.0
        unit = (math("SUBTRACT", abs(sector - 3.0), 1.0, clamp=True), math("SUBTRACT", 2.0, abs(sector - 2.0), clamp=True), math("SUBTRACT", 2.0, abs(sector - 4.0), clamp=True))
        scale = level / luminance(unit)
        bases = tuple(value * scale for value in unit)
        offsets = tuple(value - level for value in bases)
        distance = abs(offsets[0]) + abs(offsets[1]) + abs(offsets[2])
        chroma, triple = saturation / chroma_gain, level * 3.0
        excess, reach = bases[0] + bases[1] + bases[2] - triple, triple + bias
        chroma_excess, chroma_reach = chroma * excess, chroma * reach
        high_gain = math("MINIMUM", chroma_reach / math("MAXIMUM", distance - chroma_excess, 1e-6), 50.0)
        low_distance = distance * low_gain
        blend = lit(level)
        low_weight = low_distance * (1.0 - blend)
        minus_b = chroma_excess - math("MULTIPLY_ADD", distance, blend, low_weight * reach)
        discriminant = math("SQRT", math("MULTIPLY_ADD", low_weight * excess * chroma_reach, 4.0, minus_b * minus_b))
        twice_c = chroma_reach * -2.0
        near = twice_c / (minus_b - discriminant)
        far = twice_c / math("MULTIPLY_ADD", discriminant, 2.0, minus_b - discriminant)
        gain = where(blend < 1.0, where(blend > 0.0, where(near < 0.0, far, near), chroma / math("MAXIMUM", low_distance, 1e-10)), high_gain)
        red, green, blue = (math("MULTIPLY_ADD", offset, gain, level) for offset in offsets)
        return red, green, blue

    return _converter("rgb_to_hsy" if forward else "hsy_to_rgb", "RGB to HSY" if forward else "HSY to RGB", converted if forward else inverted)


# --- [MATRICES]


def spanned(points: tuple[Expr, ...], white: Term) -> Expr:
    """RGB-to-XYZ matrix of chromaticity points, columns scaled to the XYZ white."""
    columns = matrix({
        cell: value
        for column, point in enumerate(points, 1)
        for cell, value in (((1, column), point["X"] / point["Y"]), ((2, column), 1.0), ((3, column), (1.0 - point["X"] - point["Y"]) / point["Y"]))
    })
    return composed(columns, transform("Scale", transformed(white, inverted(columns), kind=bpy.types.FunctionNodeTransformDirection)))


# --- [CHANNELS]


def extreme(operation: Literal["MINIMUM", "MAXIMUM"], value: Expr) -> Expr:
    """Smallest or largest component of a vector."""
    x, y, z = (value[axis] for axis in AXES)
    return math(operation, math(operation, x, y), z)


def nonnegative(color: Expr) -> Expr:
    """Desaturates negative channels toward the non-negative channel mean."""
    level = math("MAXIMUM", vector("DOT_PRODUCT", color, (1.0 / 3.0,) * 3), 0.0)
    return mixed(math("MINIMUM", level / (level - extreme("MINIMUM", color)), 1.0), xyz(level, level, level), color)


def preserved(rendering: Expr, shaped: Expr, hue: Expr) -> Expr:
    """Restores the rendering channel order's hue across curved channels, channel sum kept."""
    swapped = rendering["X"] > rendering["Y"]

    def xy(value: Expr) -> tuple[Expr, Expr]:
        return where(swapped, value["Y"], value["X"]), where(swapped, value["X"], value["Y"])

    low, high = xy(rendering)
    below, above = rendering["Z"] < low, rendering["Z"] > high

    def ranked(value: Expr) -> tuple[Expr, Expr, Expr]:
        smaller, larger = xy(value)
        return where(below, value["Z"], smaller), where(above, larger, where(below, smaller, value["Z"])), where(above, value["Z"], larger)

    (r_min, r_mid, r_max), (f_min, f_mid, f_max) = ranked(rendering), ranked(shaped)
    share = (r_mid - r_min) / (r_max - r_min)
    naive = mixed(hue, f_mid, math("MULTIPLY_ADD", f_max - f_min, share, f_min))
    total = mixed(r_min / (r_min + r_mid) * 2.0, f_min + f_max + naive, vector("DOT_PRODUCT", shaped, (1.0,) * 3))
    rest_low, rest_high = total - f_max, total - f_min
    mid_low = mixed(hue, f_mid, mixed(share, rest_low, f_max)) / math("MULTIPLY_ADD", hue, 1.0 - share, 1.0)
    mid_high = mixed(hue, f_mid, mixed(share, f_min, rest_high)) / math("MULTIPLY_ADD", hue, share, 1.0)
    high_hue = naive > f_mid
    middle, minimum, maximum = where(high_hue, mid_high, mid_low), where(high_hue, f_min, rest_low - mid_low), where(high_hue, rest_high - mid_high, f_max)
    toward = vector("MULTIPLY_ADD", vector("SIGN", rendering - r_max), maximum - middle, maximum + minimum - middle)
    return vector("MULTIPLY_ADD", vector("SIGN", rendering - r_min), middle - minimum, toward)


# --- [LUMA_CHROMA]


def ycc(color: Expr, weights: tuple[float, float, float]) -> tuple[Expr, Expr, Expr]:
    """Splits RGB into luma and blue and red differences, each difference scaled to unit swing, over a space's luma weights.

    Args:
        color: RGB expression.
        weights: Luma weights of the space, the Y row of its RGB-to-XYZ matrix.

    Returns:
        Luma, blue difference, and red difference.
    """
    red, _, blue = weights
    level = vector("DOT_PRODUCT", color, weights)
    return level, (color["Z"] - level) / (2.0 * (1.0 - blue)), (color["X"] - level) / (2.0 * (1.0 - red))


def from_ycc(level: Expr, blue_difference: Expr, red_difference: Expr, weights: tuple[float, float, float]) -> Expr:
    """Joins luma and unit-swing blue and red differences into RGB over a space's luma weights, the inverse of `ycc`."""
    red_weight, green_weight, blue_weight = weights
    red, blue = level + red_difference * (2.0 * (1.0 - red_weight)), level + blue_difference * (2.0 * (1.0 - blue_weight))
    return xyz(red, (level - red * red_weight - blue * blue_weight) / green_weight, blue)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "AXES",
    "COLOR_INPUT",
    "COLOR_RESULT",
    "converted_color",
    "extreme",
    "from_ycc",
    "hsy",
    "logarithmic",
    "nonnegative",
    "pointwise_color",
    "preserved",
    "space_item",
    "spanned",
    "straight",
    "with_alpha",
    "ycc",
]
