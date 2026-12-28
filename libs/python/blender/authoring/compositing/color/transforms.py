"""Compositor color spaces, alpha, color balance, and channel operations."""

from collections.abc import Callable, Mapping
from functools import cache, partial
from math import log
from types import MappingProxyType
from typing import Final, Literal

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import numpy
import PyOpenColorIO
from rasm.nodes.expressions.choices import equal, where
from rasm.nodes.expressions.placement import group_input, place_group
from rasm.nodes.expressions.terms import Component, Expr, math, mixed, rgba, Scalar, Term, vector, xyz
from rasm.nodes.geometry.matrices import composed, inverted, matrix, transform, transformed
from rasm.nodes.interfaces.ports import Socket

from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.values import Value
from rasm.image_data.color.views import EmulationMode, view_members
from rasm.nodes.graphs.groups import build_group
from rasm.nodes.graphs.topology import Members, NodeGroup
from rasm.nodes.interfaces.declarations import Interface
from rasm.rasters.color.colorimetry import ST2084_CONSTANTS
from rasm.rasters.color.processors import GRAY, lin_to_log, luma, processor
from rasm.rasters.color.viewing import DisplayView
from rasm.records.faults import combined, Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

COLOR_INPUT: Final = Socket(key="image", kind=bpy.types.NodeSocketColor)
COLOR_RESULT: Final = Socket(key="result", name="Image", kind=bpy.types.NodeSocketColor)
AXES: Final[tuple[Component, Component, Component]] = ("X", "Y", "Z")
MATRIX: Final = tuple(
    Socket(key=key, kind=bpy.types.NodeSocketVector, description=description, hide_in_modifier=True)
    for key, description in (("red", "First matrix row"), ("green", "Second matrix row"), ("blue", "Third matrix row"), ("offset", "Matrix offset"))
)
SATURATION_LUMA: Final = tuple(PyOpenColorIO.CDLTransform().getSatLumaCoefs())

# --- [TYPES] ----------------------------------------------------------------------------

type ColorBalanceType = Literal["Lift/Gamma/Gain", "Offset/Power/Slope (ASC-CDL)", "White Point"]

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SPACES]


def space_item(config: PyOpenColorIO.Config, name: str) -> Outcome[str]:
    """Returns conversion-node item of a role or colorspace."""
    return space_endpoint(config, name).map(lambda endpoint: endpoint[0])


def space_endpoint(config: PyOpenColorIO.Config, name: str, /) -> Outcome[tuple[str, str]]:
    return (
        Ok((name, bpy.data.colorspace.working_space_interop_id))
        if name == PyOpenColorIO.ROLE_SCENE_LINEAR
        else option.of_optional(config.getColorSpace(name)).map(lambda space: (space.getName(), space.getInteropID())).to_result_with(partial(Fault.of, Reason.ABSENT, config.getName(), member=name))
    )


def converted_color(key: Key, config: PyOpenColorIO.Config, source: str, target: str, entering: Term) -> Outcome[Expr]:
    """Converts straight RGB between OCIO spaces using their native names and available interop IDs."""

    def build(inbound: tuple[str, str], outbound: tuple[str, str]) -> Expr:
        members: Members = {member: value for side, (name, tag) in (("from", inbound), ("to", outbound)) for member, value in ((f"{side}_color_space", name), (f"{side}_interop_id", tag)) if value}
        return Expr(kind=bpy.types.CompositorNodeConvertColorSpace, inputs=(("Image", entering),), members=members, socket="Image", socket_type=bpy.types.NodeSocketColor).keyed(key)

    return combined(space_endpoint(config, source), space_endpoint(config, target)).map(build)


def convert_to_display(image: Term, view: DisplayView, /, *, invert: Term = False, emulation: EmulationMode = "AUTO", key: Option[Key] = NOTHING) -> Expr:
    """Applies the display transform, exposure in stops, and gamma or reverses those operations."""
    node_members = view_members(view, emulation=emulation, tone=False)

    def scaled(source: Term, exposure: float) -> Expr:
        return vector("SCALE", source, 2.0**exposure)

    def gamma(source: Term, exponent: float) -> Expr:
        return Expr(kind=bpy.types.ShaderNodeGamma, inputs=(("Color", source), ("Gamma", exponent)), socket="Color", socket_type=bpy.types.NodeSocketColor)

    exposed, graded = view.exposure != 0.0, view.gamma != 1.0

    def directed[T: Term](source: T, forward: T | Expr, inverse: T | Expr) -> T | Expr:
        return inverse if invert is True else forward if invert is False else where(invert, inverse, forward) if exposed or graded else source

    entering = directed(image, scaled(image, view.exposure) if exposed else image, gamma(image, view.gamma) if graded else image)
    node = Expr(kind=bpy.types.CompositorNodeConvertToDisplay, inputs=(("Image", entering), ("Invert", invert)), members=node_members, socket="Image", socket_type=bpy.types.NodeSocketColor)
    formed = key.map(node.keyed).default_value(node)
    return directed(formed, gamma(formed, view.inverse_gamma) if graded else formed, scaled(formed, -view.exposure) if exposed else formed)


# --- [ALPHA]


def pointwise_color(key: Key, entering: Expr, operation: Callable[[Expr], Outcome[Expr]]) -> Outcome[Expr]:
    """Applies straight-color graph to associated RGB, zero alpha keeping transformed RGB."""
    return operation(straight(entering)).map(lambda adjusted: associated_color(key, adjusted, entering["Alpha"]))


def associated_color(key: Key, adjusted: Expr, alpha: Expr, /) -> Expr:
    """Associates RGB with alpha while keeping transformed RGB at zero alpha."""
    restored = with_alpha(adjusted, alpha)
    associated = Expr(kind=bpy.types.CompositorNodePremulKey, inputs=(("Image", restored),), socket="Image", socket_type=bpy.types.NodeSocketColor)
    return where(equal(alpha, 0.0), restored, associated).keyed(key)


def straight(image: Term) -> Expr:
    """Divides associated color by its alpha through Alpha Convert."""
    return Expr(kind=bpy.types.CompositorNodePremulKey, inputs=(("Image", image), ("Type", "To Straight")), socket="Image", socket_type=bpy.types.NodeSocketColor)


def with_alpha(image: Term, alpha: Term, *, masked: bool = False) -> Expr:
    """Sets an image's alpha through Set Alpha, replacing it, or scaling every channel by it where `masked`."""
    return Expr(
        kind=bpy.types.CompositorNodeSetAlpha, inputs=(("Image", image), ("Alpha", alpha), ("Type", "Apply Mask" if masked else "Replace Alpha")), socket="Image", socket_type=bpy.types.NodeSocketColor
    )


# --- [COORDINATES]


def logarithmic(direction: PyOpenColorIO.TransformDirection, image: Term) -> Outcome[Expr]:
    """Places OCIO channel stop coordinates of an image, the LogCamera encoding forward and its decoding inverse."""
    return logarithmic_group(direction).map(lambda group: place_group(group, {COLOR_INPUT.key: image}, COLOR_RESULT.key))


@cache
def logarithmic_group(direction: PyOpenColorIO.TransformDirection) -> Outcome[NodeGroup]:
    """Builds OCIO channel stop coordinates from LogCamera parameters."""
    log_tx = lin_to_log()
    base, forward = log_tx.getBase(), direction == PyOpenColorIO.TRANSFORM_DIR_FORWARD
    log_slope, log_offset, lin_slope, lin_offset, lin_break = (
        log_tx.getLogSideSlopeValue(),
        log_tx.getLogSideOffsetValue(),
        log_tx.getLinSideSlopeValue(),
        log_tx.getLinSideOffsetValue(),
        log_tx.getLinSideBreakValue(),
    )
    argument = tuple(slope * point + offset for slope, point, offset in zip(lin_slope, lin_break, lin_offset))
    log_break = tuple(side * log(value, base) + shift for side, value, shift in zip(log_slope, argument, log_offset))
    linear_slope = log_tx.getLinearSlopeValue() if log_tx.isLinearSlopeValueSet() else tuple(side * slope / (value * log(base)) for side, slope, value in zip(log_slope, lin_slope, argument))
    linear_offset = tuple(held - slope * point for held, slope, point in zip(log_break, linear_slope, lin_break))

    def encoded(value: Expr, at: int) -> Expr:
        logged = math("MULTIPLY_ADD", math("LOGARITHM", math("MULTIPLY_ADD", value, lin_slope[at], lin_offset[at]), base), log_slope[at], log_offset[at])
        return where(value < lin_break[at], math("MULTIPLY_ADD", value, linear_slope[at], linear_offset[at]), logged)

    def decoded(value: Expr, at: int) -> Expr:
        powered = math("POWER", base, math("MULTIPLY_ADD", value, 1.0 / log_slope[at], -log_offset[at] / log_slope[at]))
        linear = math("MULTIPLY_ADD", value, 1.0 / linear_slope[at], -linear_offset[at] / linear_slope[at])
        return where(value < log_break[at], linear, math("MULTIPLY_ADD", powered, 1.0 / lin_slope[at], -lin_offset[at] / lin_slope[at]))

    key, title, channel = ("lin_to_log", "Lin to Log", encoded) if forward else ("log_to_lin", "Log to Lin", decoded)
    return rgb_converter_group(key, title, lambda red, green, blue: (channel(red, 0), channel(green, 1), channel(blue, 2)))


def hsy(config: PyOpenColorIO.Config, direction: PyOpenColorIO.TransformDirection, image: Term) -> Outcome[Expr]:
    """Places OCIO linear HSY coordinates of an image over the configuration's scene-linear luma weights."""
    return luma(config).bind(lambda weights: hsy_group(direction, tuple(map(float, weights)))).map(lambda group: place_group(group, {COLOR_INPUT.key: image}, COLOR_RESULT.key))


@cache
def hsy_group(direction: PyOpenColorIO.TransformDirection, weights: tuple[float, ...]) -> Outcome[NodeGroup]:
    """HSY group of one direction and luma weight triple."""
    low_luma, high_luma, low_gain, bias, chroma_gain = 0.001, 0.01, 5.0, 0.15, 1.4
    forward = direction == PyOpenColorIO.TRANSFORM_DIR_FORWARD

    def luminance(values: tuple[Expr, Expr, Expr]) -> Expr:
        red, green, blue = (value * weight for value, weight in zip(values, weights))
        return red + green + blue

    def lit(level: Expr) -> Expr:
        return math("MULTIPLY_ADD", level, 1.0 / (high_luma - low_luma), -low_luma / (high_luma - low_luma), clamp=True)

    def forward_hsy(first: Expr, second: Expr, third: Expr) -> tuple[Expr, Expr, Expr]:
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

    def inverse_hsy(hue: Expr, saturation: Expr, level: Expr) -> tuple[Expr, Expr, Expr]:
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

    return rgb_converter_group("rgb_to_hsy" if forward else "hsy_to_rgb", "RGB to HSY" if forward else "HSY to RGB", forward_hsy if forward else inverse_hsy)


def rgb_converter_group(key: Key, name: str, body: Callable[[Expr, Expr, Expr], tuple[Expr, Expr, Expr]]) -> Outcome[NodeGroup]:
    """Converts RGB channels and passes alpha unchanged."""
    image = group_input(COLOR_INPUT.key, bpy.types.NodeSocketColor)
    rgb = body(image["Red"], image["Green"], image["Blue"])
    return build_group(key, Interface(inputs=(COLOR_INPUT,), outputs=(COLOR_RESULT,)), {COLOR_RESULT.key: rgba(*rgb, image["Alpha"])}, bpy.types.CompositorNodeTree, name=Some(name))


def ycc(color: Expr, weights: tuple[float, float, float]) -> tuple[Expr, Expr, Expr]:
    """Splits RGB into luma and blue and red differences, each difference scaled to unit swing, over a space's luma weights."""
    red, _, blue = weights
    level = vector("DOT_PRODUCT", color, weights)
    return level, (color["Z"] - level) / (2.0 * (1.0 - blue)), (color["X"] - level) / (2.0 * (1.0 - red))


def from_ycc(level: Expr, blue_difference: Expr, red_difference: Expr, weights: tuple[float, float, float]) -> Expr:
    """Joins luma and unit-swing blue and red differences into RGB over a space's luma weights, the inverse of `ycc`."""
    red_weight, green_weight, blue_weight = weights
    red, blue = level + red_difference * (2.0 * (1.0 - red_weight)), level + blue_difference * (2.0 * (1.0 - blue_weight))
    return xyz(red, (level - red * red_weight - blue * blue_weight) / green_weight, blue)


# --- [MATRICES]


def matrix_values(config: PyOpenColorIO.Config, transform_op: PyOpenColorIO.Transform) -> Outcome[dict[Key, Value]]:
    """Returns the `MATRIX` values of a transform its optimized processor reduces to one matrix, refusing any other operation."""

    def reduced(processed: PyOpenColorIO.Processor) -> Outcome[dict[Key, Value]]:
        match list(processed.getOptimizedProcessor(PyOpenColorIO.OPTIMIZATION_DEFAULT).createGroupTransform()) or [PyOpenColorIO.MatrixTransform()]:
            case [PyOpenColorIO.MatrixTransform() as held]:
                rows = numpy.asarray(held.getMatrix(), dtype=numpy.float64).reshape(4, 4)[:3, :3].tolist()
                return Ok({socket.key: tuple(row) for socket, row in zip(MATRIX, (*rows, held.getOffset()[:3]), strict=True)})
            case operations:
                return Error(Fault.of(Reason.OUTSIDE, type(transform_op), ", ".join(type(operation).__name__ for operation in operations), member=PyOpenColorIO.MatrixTransform))

    return processor(config, transform_op).bind(reduced)


def matrixed(color: Expr, rows: tuple[Expr, Expr, Expr], offset: Expr) -> Expr:
    """Applies RGB matrix rows and their offset, the `MATRIX` inputs, to straight RGB."""
    cells = {
        (row, column): value for row, (held, axis) in enumerate(zip(rows, AXES), 1) for column, value in (*((column, held[component]) for column, component in enumerate(AXES, 1)), (4, offset[axis]))
    }
    return transformed(color, matrix(cells))


def spanned(points: tuple[Expr, ...], white: Term) -> Expr:
    """RGB-to-XYZ matrix of chromaticity points, columns scaled to the XYZ white."""
    columns = matrix({
        cell: value
        for column, point in enumerate(points, 1)
        for cell, value in (((1, column), point["X"] / point["Y"]), ((2, column), 1.0), ((3, column), (1.0 - point["X"] - point["Y"]) / point["Y"]))
    })
    return composed(columns, transform(scale=transformed(white, inverted(columns), kind=bpy.types.FunctionNodeTransformDirection)))


# --- [GRADING]


def color_balance(image: Term, kind: ColorBalanceType = "Lift/Gamma/Gain", /, *, factor: Term = 1.0, inputs: Mapping[str | int, Term] | Mapping[str, Term] = MappingProxyType({})) -> Expr:
    """Applies the selected color balance method with the supplied input controls."""
    merged: dict[str | int, Term] = {"Image": image, "Factor": factor, "Type": kind, **inputs}
    return Expr(kind=bpy.types.CompositorNodeColorBalance, inputs=tuple(merged.items()), socket="Image", socket_type=bpy.types.NodeSocketColor)


def cdl(color: Expr, slope: Expr, offset: Expr, power: Expr, saturation: Scalar) -> Expr:
    """ASC CDL in OCIO's `CDL_NO_CLAMP` style, negative slopes passing power unchanged, saturation about OCIO's CDL luma."""
    sloped = vector("MULTIPLY_ADD", color, slope, offset)
    return saturated(vector("POWER", vector("MAXIMUM", sloped, (0.0, 0.0, 0.0)), power) + vector("MINIMUM", sloped, (0.0, 0.0, 0.0)), saturation)


def primary(
    color: Expr,
    *,
    offset: Expr | tuple[float, float, float] = (0.0, 0.0, 0.0),
    exposure: Expr | tuple[float, float, float] = (0.0, 0.0, 0.0),
    contrast: Expr | tuple[float, float, float] = (1.0, 1.0, 1.0),
    pivot: Option[Scalar] = NOTHING,
    saturation: Scalar = 1.0,
) -> Expr:
    """`GradingPrimaryTransform` in `GRADING_LIN` style: offset, exposure in stops, signed power contrast about `GRAY * 2^pivot`, and saturation."""
    exposed = vector("MULTIPLY", vector("ADD", color, offset), vector("POWER", (2.0, 2.0, 2.0), exposure))
    center = math("MULTIPLY", GRAY, math("POWER", 2.0, pivot.default_with(lambda: PyOpenColorIO.GradingPrimary(PyOpenColorIO.GRADING_LIN).pivot)))
    contrasted = vector("MULTIPLY", vector("SIGN", exposed), vector("SCALE", vector("POWER", vector("DIVIDE", vector("ABSOLUTE", exposed), xyz(center, center, center)), contrast), center))
    return saturated(contrasted, saturation)


def saturated(color: Expr, saturation: Scalar) -> Expr:
    """Scales RGB away from OCIO's CDL luma by a saturation."""
    level = vector("DOT_PRODUCT", color, SATURATION_LUMA)
    return vector("MULTIPLY_ADD", color - level, saturation, level)


# --- [GAMUT]


def gamut_compression(color: Expr, *, limits: tuple[Expr | float, Expr | float, Expr | float], thresholds: tuple[Expr | float, Expr | float, Expr | float], power: Expr | float) -> Expr:
    """`FixedFunctionTransform` `FIXED_FUNCTION_ACES_GAMUT_COMP_13` with bounded powers and a defined zero-achromatic case."""
    channels = (color["Red"], color["Green"], color["Blue"])
    achromatic = math("MAXIMUM", math("MAXIMUM", channels[0], channels[1]), channels[2])
    sign, inverse = math("SIGN", achromatic), 1.0 / power

    def channel(value: Expr, bound: Expr | float, floor: Expr | float) -> Expr:
        headroom = 1.0 - floor
        scale = headroom / (1.0 - (headroom / (bound - floor)) ** power) ** inverse
        distance = sign - value / abs(achromatic)
        excess = math("MAXIMUM", distance - floor, 0.0)
        lower = math("MINIMUM", excess, scale)
        pulled = math("MINIMUM", distance, floor) + lower / (1.0 + (lower / math("MAXIMUM", excess, scale)) ** power) ** inverse
        return where(floor < distance, achromatic * (1.0 - sign * pulled), where(abs(sign), value, 0.0))

    return rgba(*map(channel, channels, limits, thresholds))


def nonnegative(color: Expr) -> Expr:
    """Desaturates negative channels toward the non-negative channel mean."""
    level = math("MAXIMUM", vector("DOT_PRODUCT", color, (1.0 / 3.0,) * 3), 0.0)
    return mixed(math("MINIMUM", level / (level - extreme("MINIMUM", color)), 1.0), xyz(level, level, level), color)


def extreme(operation: Literal["MINIMUM", "MAXIMUM"], value: Expr) -> Expr:
    """Smallest or largest component of a vector."""
    x, y, z = (value[axis] for axis in AXES)
    return math(operation, math(operation, x, y), z)


# --- [TONE]


def st2084(values: Expr, direction: PyOpenColorIO.TransformDirection) -> Expr:
    """Encodes luminance relative to the 10,000 nit peak of SMPTE ST 2084."""
    c = ST2084_CONSTANTS
    match direction:
        case PyOpenColorIO.TRANSFORM_DIR_FORWARD:
            powered = vector("POWER", vector("MAXIMUM", values, (0.0, 0.0, 0.0)), (c.m1,) * 3)
            return vector("POWER", vector("DIVIDE", vector("MULTIPLY_ADD", powered, (c.c2,) * 3, (c.c1,) * 3), vector("MULTIPLY_ADD", powered, (c.c3,) * 3, (1.0,) * 3)), (c.m2,) * 3)
        case _:
            powered = vector("POWER", vector("MAXIMUM", values, (0.0, 0.0, 0.0)), (1.0 / c.m2,) * 3)
            return vector("POWER", vector("DIVIDE", vector("MAXIMUM", powered - (c.c1,) * 3, (0.0, 0.0, 0.0)), vector("MULTIPLY_ADD", powered, (-c.c3,) * 3, (c.c2,) * 3)), (1.0 / c.m1,) * 3)


def eetf(codes: Expr, *, source: Scalar, target: Scalar, black: Scalar = 0.0, knee: Scalar = 0.5) -> Expr:
    """BT.2390 EETF over PQ codes relative to the source peak code: Hermite shoulder into target peak and black lift, peaks in nits."""
    limit = math("MINIMUM", target, source)
    encoded = st2084(vector("DIVIDE", xyz(source, limit, math("MULTIPLY", black, limit)), (ST2084_CONSTANTS.peak,) * 3), PyOpenColorIO.TRANSFORM_DIR_FORWARD)
    reference = encoded["X"]
    peak, floor = encoded["Y"] / reference, encoded["Z"] / reference
    start = math("MULTIPLY_ADD", knee, peak - 1.0, peak)
    exponent = math("MINIMUM", 1.0 / floor, 4.0)
    gain = 1.0 / ((1.0 - peak) ** exponent * (floor / peak) + 1.0)
    lift = gain * floor
    clipped = vector("MINIMUM", vector("MAXIMUM", vector("DIVIDE", codes, reference), (0.0, 0.0, 0.0)), (1.0, 1.0, 1.0))
    position = vector("MAXIMUM", clipped - start, (0.0, 0.0, 0.0)) / (1.0 - start)
    rolled = position * position * (position * (start + 1.0 - 2.0 * peak) + (peak * 3.0 - 2.0 - start)) + clipped
    lifted = rolled * gain + ((1.0 - rolled) ** exponent * lift + (floor - lift))
    return vector("SCALE", vector("MINIMUM", vector("MAXIMUM", lifted, floor), peak), reference)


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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "AXES",
    "COLOR_INPUT",
    "COLOR_RESULT",
    "ColorBalanceType",
    "associated_color",
    "cdl",
    "color_balance",
    "convert_to_display",
    "converted_color",
    "eetf",
    "extreme",
    "from_ycc",
    "gamut_compression",
    "hsy",
    "logarithmic",
    "matrix_values",
    "matrixed",
    "nonnegative",
    "pointwise_color",
    "preserved",
    "primary",
    "space_item",
    "spanned",
    "st2084",
    "straight",
    "with_alpha",
    "ycc",
]
