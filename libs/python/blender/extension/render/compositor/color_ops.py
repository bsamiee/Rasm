"""Compositor color operations: OCIO colorspace conversions with 5.4 interop IDs, Convert to Display, 5.4 socket-driven Color Balance and Glare, grading nodes, ST.2084/BT.2390 EETF, and tetrahedral LUT tables."""

from collections.abc import Callable, Mapping
from functools import cache, partial, reduce
from itertools import starmap
from math import log
from types import MappingProxyType
from typing import Annotated, Final, Literal

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.imaging.color.colorimetry import ST2084_CONSTANTS
from rasm.imaging.color.luts import cube_split, Lattice, Logarithmic, Rational, Uniform
from rasm.imaging.color.processors import color_space, converted, DisplayView, GRAY, lin_to_log, luma, processor
from rasm.imaging.files.buffers import applied
from rasm.records import combined, content_hash, Fault, Outcome, Reason

from ...data.ids.images import Tag
from ...data.ids.ownership import Ownership, Saved
from ...data.lifecycle.identity import Key
from ...data.rna.descriptors import Value
from ...nodes.expressions import built, grouped, placed
from ...nodes.graph import (
    Component,
    composed,
    equal,
    Expr,
    Generated,
    group_input,
    inverted,
    math,
    matrix,
    Members,
    mixed,
    Points,
    rgba,
    Scalar,
    switched,
    Term,
    transform,
    transformed,
    vector,
    where,
    xyz,
)
from ...nodes.interface import Interface, Socket
from ...nodes.reconcile import NodeGroup
from ..color.spaces import ColorManagement, EmulationMode, file_colorspace

# --- [TYPES] ----------------------------------------------------------------------------

type ColorBalanceType = Literal["Lift/Gamma/Gain", "Offset/Power/Slope (ASC-CDL)", "White Point"]
type GlareType = Literal["Bloom", "Ghosts", "Streaks", "Fog Glow", "Simple Star", "Sun Beams", "Kernel"]
type GlareQuality = Literal["High", "Medium", "Low"]

# --- [CONSTANTS] ------------------------------------------------------------------------

COLOR_INPUT: Final = Socket(key="image", kind=bpy.types.NodeSocketColor)
COLOR_RESULT: Final = Socket(key="result", name="Image", kind=bpy.types.NodeSocketColor)
AXES: Final[tuple[Component, Component, Component]] = ("X", "Y", "Z")
MATRIX: Final = tuple(
    Socket(key=key, kind=bpy.types.NodeSocketVector, description=description, hide_in_modifier=True)
    for key, description in (("red", "First matrix row"), ("green", "Second matrix row"), ("blue", "Third matrix row"), ("offset", "Matrix offset"))
)
TILES: Final = Ownership(kind=bpy.types.Image, key="table", saved=Saved.USED)
SATURATION_LUMA: Final = tuple(PyOpenColorIO.CDLTransform().getSatLumaCoefs())

# --- [MODELS] ---------------------------------------------------------------------------


class Zone(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """One `GradingRGBMSW` zone of `GradingToneTransform` as node terms: channel adjustments, master adjustment, start, and width in stops."""

    rgb: tuple[Expr, Expr, Expr]
    master: Expr
    start: Expr
    width: Expr


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SPACES]


def space_item(config: PyOpenColorIO.Config, name: str) -> Outcome[str]:
    """Returns conversion-node item of a role or colorspace."""
    return (
        Ok(name)
        if name == PyOpenColorIO.ROLE_SCENE_LINEAR
        else option.of_optional(config.getColorSpace(name)).map(PyOpenColorIO.ColorSpace.getName).to_result_with(partial(Fault.of, Reason.ABSENT, config.getName(), member=name))
    )


def interop_item(config: PyOpenColorIO.Config, name: str) -> Option[str]:
    """Resolves the ASWF Color Interop Forum identifier for `name` from `config` or Blender 5.4 `bpy.data.colorspace`, absent when untagged."""
    resolved = color_space(config, name).to_option().map(PyOpenColorIO.ColorSpace.getInteropID).filter(bool)
    if resolved.is_some():
        return resolved
    if name == PyOpenColorIO.ROLE_SCENE_LINEAR:
        return Some(file_colorspace().working_space_interop_id).filter(bool)
    return NOTHING


def converted_color(key: Key, config: PyOpenColorIO.Config, source: str, target: str, entering: Term) -> Outcome[Expr]:
    """Converts straight RGB between colorspaces via Blender 5.4 `CompositorNodeConvertColorSpace`, populating both names and interop IDs when available."""

    def build(source_space: str, target_space: str) -> Expr:
        members: dict[str, str] = {"from_color_space": source_space, "to_color_space": target_space}
        source_interop = interop_item(config, source)
        target_interop = interop_item(config, target)
        full_members: Members = {
            **members,
            **({"from_interop_id": source_interop.value} if source_interop.is_some() else {}),
            **({"to_interop_id": target_interop.value} if target_interop.is_some() else {}),
        }
        return Expr(kind=bpy.types.CompositorNodeConvertColorSpace, inputs=(("Image", entering),), members=full_members, socket="Image", socket_type=bpy.types.NodeSocketColor).keyed(key)

    return combined(build, space_item(config, source), space_item(config, target))


def convert_to_display(image: Term, view: DisplayView, /, *, invert: Term = False, emulation: EmulationMode = "AUTO", key: Option[Key] = NOTHING) -> Expr:
    """Builds Blender 5.4 `CompositorNodeConvertToDisplay` with exposure and `ShaderNodeGamma` in forward (`invert=False`) or exact inverse (`invert=True`) order."""
    management = ColorManagement.of(view, emulation=emulation)
    node_members = msgspec.structs.replace(management, view_settings=msgspec.structs.replace(management.view_settings, exposure=msgspec.UNSET, gamma=msgspec.UNSET)).members()

    def apply_gamma(source: Term, exponent: float) -> Expr:
        return Expr(kind=bpy.types.ShaderNodeGamma, inputs=(("Color", source), ("Gamma", exponent)), socket="Color", socket_type=bpy.types.NodeSocketColor)

    match invert:
        case bool() as reversed_dir if not reversed_dir:
            entering = vector("SCALE", image, 2.0**view.exposure) if view.exposure else image
            node = Expr(kind=bpy.types.CompositorNodeConvertToDisplay, inputs=(("Image", entering), ("Invert", False)), members=node_members, socket="Image", socket_type=bpy.types.NodeSocketColor)
            formed = key.map(node.keyed).default_value(node)
            return apply_gamma(formed, view.inverse_gamma) if view.gamma != 1.0 else formed
        case bool():
            entering = apply_gamma(image, view.gamma) if view.gamma != 1.0 else image
            node = Expr(kind=bpy.types.CompositorNodeConvertToDisplay, inputs=(("Image", entering), ("Invert", True)), members=node_members, socket="Image", socket_type=bpy.types.NodeSocketColor)
            formed = key.map(node.keyed).default_value(node)
            return vector("SCALE", formed, 2.0 ** (-view.exposure)) if view.exposure else formed
        case _:
            forward_in = vector("SCALE", image, 2.0**view.exposure) if view.exposure else image
            inverse_in = apply_gamma(image, view.gamma) if view.gamma != 1.0 else image
            entering = where(invert, inverse_in, forward_in) if view.exposure or view.gamma != 1.0 else image
            node = Expr(kind=bpy.types.CompositorNodeConvertToDisplay, inputs=(("Image", entering), ("Invert", invert)), members=node_members, socket="Image", socket_type=bpy.types.NodeSocketColor)
            formed = key.map(node.keyed).default_value(node)
            if not view.exposure and view.gamma == 1.0:
                return formed
            forward_out = apply_gamma(formed, view.inverse_gamma) if view.gamma != 1.0 else formed
            inverse_out = vector("SCALE", formed, 2.0 ** (-view.exposure)) if view.exposure else formed
            return where(invert, inverse_out, forward_out)


def color_balance(image: Term, kind: ColorBalanceType = "Lift/Gamma/Gain", /, *, factor: Term = 1.0, inputs: Mapping[str, Term] = MappingProxyType({})) -> Expr:
    """Builds Blender 5.4 `CompositorNodeColorBalance` driven strictly through Menu and value input sockets (`Type`, `Input Temperature`, `Output Temperature`, `Color Lift`, etc.)."""
    merged: dict[str, Term] = {"Image": image, "Factor": factor, "Type": kind, **inputs}
    return Expr(kind=bpy.types.CompositorNodeColorBalance, inputs=tuple(merged.items()), socket="Image", socket_type=bpy.types.NodeSocketColor)


def glare(
    image: Term,
    kind: GlareType = "Fog Glow",
    /,
    *,
    quality: GlareQuality = "High",
    threshold: Term = 0.0,
    smoothness: Term = 0.0,
    inputs: Mapping[str, Term] = MappingProxyType({}),
    output: Literal["Image", "Glare", "Highlights"] = "Glare",
) -> Expr:
    """Builds Blender 5.4 `CompositorNodeGlare` driven strictly through Menu and value input sockets (`Type`, `Quality`, `Highlights Threshold`, `Kernel Data Type`, etc.)."""
    merged: dict[str, Term] = {"Image": image, "Type": kind, "Quality": quality, "Highlights Threshold": threshold, "Highlights Smoothness": smoothness, **inputs}
    return Expr(kind=bpy.types.CompositorNodeGlare, inputs=tuple(merged.items()), socket=output, socket_type=bpy.types.NodeSocketColor)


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


def rgb_converter_group(key: Key, name: str, body: Callable[[Expr, Expr, Expr], tuple[Expr, Expr, Expr]]) -> Outcome[NodeGroup]:
    """Converts RGB channels and passes alpha unchanged."""
    image = group_input(COLOR_INPUT.key, bpy.types.NodeSocketColor)
    rgb = body(image["Red"], image["Green"], image["Blue"])
    return built(key, Interface(inputs=(COLOR_INPUT,), outputs=(COLOR_RESULT,)), {COLOR_RESULT.key: rgba(*rgb, image["Alpha"])}, bpy.types.CompositorNodeTree, name=Some(name))


def logarithmic(direction: PyOpenColorIO.TransformDirection, image: Term) -> Outcome[Expr]:
    """Places OCIO channel stop coordinates of an image, the LogCamera encoding forward and its decoding inverse."""
    return logarithmic_group(direction).map(lambda group: placed(group, {COLOR_INPUT.key: image}, COLOR_RESULT.key))


def hsy(config: PyOpenColorIO.Config, direction: PyOpenColorIO.TransformDirection, image: Term) -> Outcome[Expr]:
    """Places OCIO linear HSY coordinates of an image over the configuration's scene-linear luma weights."""
    return luma(config).bind(lambda weights: hsy_group(direction, tuple(map(float, weights)))).map(lambda group: placed(group, {COLOR_INPUT.key: image}, COLOR_RESULT.key))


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


# --- [MATRICES_AND_CHANNELS]


def spanned(points: tuple[Expr, ...], white: Term) -> Expr:
    """RGB-to-XYZ matrix of chromaticity points, columns scaled to the XYZ white."""
    columns = matrix({
        cell: value
        for column, point in enumerate(points, 1)
        for cell, value in (((1, column), point["X"] / point["Y"]), ((2, column), 1.0), ((3, column), (1.0 - point["X"] - point["Y"]) / point["Y"]))
    })
    return composed(columns, transform("Scale", transformed(white, inverted(columns), kind=bpy.types.FunctionNodeTransformDirection)))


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


# --- [GRADES]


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


def saturated(color: Expr, saturation: Scalar) -> Expr:
    """Scales RGB away from OCIO's CDL luma by a saturation."""
    level = vector("DOT_PRODUCT", color, SATURATION_LUMA)
    return vector("MULTIPLY_ADD", color - level, saturation, level)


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


# --- [TONES]


@grouped(kind=bpy.types.CompositorNodeTree, key=Some("grades_segment"))
def tone_segment(value: Expr | float, start: Expr | float, end: Expr | float, level: Expr | float, start_slope: Expr | float, end_slope: Expr | float) -> Expr:
    """Quadratic piece with linear slope between endpoints."""
    run = value - start
    return math("MULTIPLY_ADD", run, math("MULTIPLY_ADD", run / (end - start) * 0.5, end_slope - start_slope, start_slope), level)


@grouped(kind=bpy.types.CompositorNodeTree, key=Some("grades_inverse"))
def tone_inverse(value: Expr, start: Expr, end: Expr, level: Expr, start_slope: Expr | float, end_slope: Expr | float) -> Expr:
    """Stable root of quadratic piece."""
    span, constant = end - start, level - value
    linear = start_slope * span
    root = math("SQRT", math("MULTIPLY_ADD", (end_slope - start_slope) * span * constant, -2.0, linear * linear))
    return math("MULTIPLY_ADD", constant * -2.0 / (root + linear), span, start)


@grouped(kind=bpy.types.CompositorNodeTree, key=Some("grades_pivot"))
def tone_pivot(value: Expr, low: Expr, high: Expr, low_slope: Expr | float, high_slope: Expr | float, reverse: Expr) -> Expr:
    """Forward and inverse quadratic pairs joined at pivot midpoint."""
    middle, knee = math("MULTIPLY_ADD", high - low, 0.5, low), math("MULTIPLY_ADD", low_slope + high_slope, -0.5, 2.0)
    crest = tone_segment(middle, low, middle, low, low_slope, knee)
    below, above, under, within = value - low, value - high, value < low, value < high
    rising = where(value < middle, tone_segment(value, low, middle, low, low_slope, knee), tone_segment(value, middle, high, crest, knee, high_slope))
    falling = where(value < crest, tone_inverse(value, low, middle, low, low_slope, knee), tone_inverse(value, middle, high, crest, knee, high_slope))
    forward = where(within, where(under, math("MULTIPLY_ADD", below, low_slope, low), rising), math("MULTIPLY_ADD", above, high_slope, high))
    return switched(reverse, forward, where(within, where(under, below / low_slope + low, falling), above / high_slope + high))


@grouped(kind=bpy.types.CompositorNodeTree, key=Some("grades_slope"))
def tone_slope(adjustment: Expr) -> Expr:
    """OCIO end slope symmetric about adjustment one."""
    return math("MAXIMUM", 1.0 - abs(adjustment - 1.0), 0.01)


@grouped(kind=bpy.types.CompositorNodeTree, key=Some("grades_highlights"))
def tone_highlights(value: Expr, adjustment: Expr, start: Expr, width: Expr) -> Expr:
    """Highlight pivot pair with minimum gap."""
    pivot = start + width
    return tone_pivot(value, math("MINIMUM", start, pivot - 0.01), pivot, 1.0, tone_slope(adjustment), adjustment < 1.0)


@grouped(kind=bpy.types.CompositorNodeTree, key=Some("grades_shadows"))
def tone_shadows(value: Expr, adjustment: Expr, start: Expr, width: Expr) -> Expr:
    """Shadow pivot pair with minimum gap."""
    pivot = start - width
    return tone_pivot(value, pivot, math("MAXIMUM", start, pivot + 0.01), tone_slope(adjustment), 1.0, adjustment > 1.0)


@grouped(kind=bpy.types.CompositorNodeTree, key=Some("grades_midtones"))
def tone_midtones(value: Expr, adjustment: Expr, start: Expr, width: Expr) -> Expr:
    """Equal-area midtone curve between linear-style endpoints."""
    low, high = -5.5, 7.5
    extent = math("MINIMUM", math("MAXIMUM", width, 0.01), 12.35)
    reach, tenth = extent * 0.51, extent * -0.1
    center = math("MINIMUM", math("MAXIMUM", start, reach + low), high - reach)
    first = math("MULTIPLY_ADD", extent, -0.5, center)
    second, third, fourth = math("MULTIPLY_ADD", extent, 0.25, first), math("MULTIPLY_ADD", extent, 0.75, first), first + extent
    swing = math("MULTIPLY_ADD", math("MINIMUM", math("MAXIMUM", adjustment, 0.01), 1.99), 0.9, -0.9)
    fall = math("MULTIPLY_ADD", swing, math("MULTIPLY_ADD", first - low, -0.4, tenth) / (high - third), 1.0)
    rise = math("MULTIPLY_ADD", swing, math("MULTIPLY_ADD", high - fourth, -0.4, tenth) / (low - second), 1.0)
    upper = center > 1.0
    knots: tuple[Expr | float, ...] = (low, first, second, third, fourth, high)
    slopes: tuple[Expr | float, ...] = (1.0, switched(upper, math("MULTIPLY_ADD", swing, 0.4, 1.0), rise), swing + 1.0, 1.0 - swing, switched(upper, fall, math("MULTIPLY_ADD", swing, -0.4, 1.0)), 1.0)
    spans = tuple(zip(knots, knots[1:], slopes, slopes[1:]))
    levels = reduce(lambda held, span: (*held, tone_segment(span[1], span[0], span[1], held[-1], span[2], span[3])), spans, knots[:1])
    pieces = tuple(tone_segment(value, left, right, level, entering, leaving) for (left, right, entering, leaving), level in zip(spans, levels))
    picked = reduce(lambda previous, step: where(value < step[0], previous, step[1]), zip(knots[1:-1], pieces[1:]), pieces[0])
    return where(value < high, where(value < low, value, picked), value - high + levels[-1])


@grouped(kind=bpy.types.CompositorNodeTree, key=Some("grades_whites"))
def tone_whites(value: Expr, adjustment: Expr, start: Expr, width: Expr) -> Expr:
    """White compression and inverse expansion with quadratic HDR extension."""
    end, slope = start + width, tone_slope(adjustment)
    mean = slope + 1.0
    gain, flat, under, inside = mean * 0.5, 1.0 / slope, value < start, value < end
    falling = where(under, value, where(inside, tone_segment(value, start, end, start, 1.0, slope), math("MULTIPLY_ADD", value - end, slope, math("MULTIPLY_ADD", mean, width * 0.5, start))))
    square = (flat - 1.0 / math("MULTIPLY_ADD", slope, 0.99, 0.01)) * 50.0 / width
    twice = square * end
    linear = math("MULTIPLY_ADD", twice, -2.0, flat)
    quadratic = math("MULTIPLY_ADD", math("MULTIPLY_ADD", square, value, linear), value, width / gain + start - (twice + linear) * end)
    back = (tone_inverse(math("MULTIPLY_ADD", value - start, gain, start), start, end, start, 1.0, slope) - start) / gain + start
    return switched(adjustment < 1.0, where(inside, where(under, value, back), quadratic), falling)


@grouped(kind=bpy.types.CompositorNodeTree, key=Some("grades_blacks"))
def tone_blacks(value: Expr, adjustment: Expr, start: Expr, width: Expr) -> Expr:
    """Black compression and inverse expansion from shadow-derived start."""
    low, slope = start - width, tone_slope(adjustment)
    mean = slope + 1.0
    floor, gain, inside = start - mean * (width * 0.5), mean * 0.5, value < start
    falling = where(value < low, math("MULTIPLY_ADD", value - low, slope, floor), where(inside, tone_segment(value, low, start, floor, slope, 1.0), value))
    scaled = math("MULTIPLY_ADD", value - start, gain, start)
    inner = where(scaled < floor, (scaled - floor) / slope + low, tone_inverse(scaled, low, start, floor, slope, 1.0))
    return switched(adjustment > 1.0, where(inside, (inner - start) / gain + start, value), falling)


@grouped(kind=bpy.types.CompositorNodeTree, key=Some("grades_contrast_end"))
def tone_contrast_end(value: Expr, gain: Expr, limit: Expr | float) -> Expr:
    """Contrast shoulder, reflected for negative endpoint."""
    flat, level = 1.0 / gain, limit * 0.25
    first = flat * level
    least, doubled = (limit - first) * 0.3, limit / (gain + 1.0) * 2.0
    last = doubled - first
    wide, narrow, middle = limit < last, last - first < least, math("MULTIPLY_ADD", least, 0.5, first)
    start, end = switched(wide, first, doubled - limit), switched(wide, switched(narrow, last, first + least), limit)
    slope = switched(wide, switched(narrow, flat, (limit - gain * middle) / (limit - middle)), flat)
    tail = math("MULTIPLY_ADD", value - end, slope, tone_segment(end, start, end, level, gain, slope))
    return where(value < end, where(value < start, value * gain, tone_segment(value, start, end, level, gain, slope)), tail)


@grouped(kind=bpy.types.CompositorNodeTree, key=Some("grades_contrast"))
def tone_contrast(value: Expr, contrast: Expr) -> Expr:
    """S-contrast with independent positive and negative shoulders."""
    steep = 1.0 / math("MULTIPLY_ADD", math("MINIMUM", contrast, 1.99), -0.8125, 1.8125)
    gain = switched(contrast > 1.0, math("MULTIPLY_ADD", math("MAXIMUM", contrast, 0.01), 0.71875, 0.28125), steep)
    return where(value < 0.0, -tone_contrast_end(-value, gain, 5.5), tone_contrast_end(value, gain, 6.5))


def tone(color: Expr, *, blacks: Zone, shadows: Zone, midtones: Zone, highlights: Zone, whites: Zone, contrast: Expr) -> Outcome[Expr]:
    """`GradingToneTransform` in `GRADING_LIN` style on OCIO's log stop axis: zone chain per channel with master placement, then S-contrast."""
    whites_start, whites_end = (tone_highlights(edge, highlights.master, highlights.start, highlights.width) for edge in (whites.start, whites.start + whites.width))
    blacks_start, blacks_end = (tone_shadows(edge, shadows.master, shadows.start, shadows.width) for edge in (blacks.start, blacks.start - blacks.width))
    placed_zones = (
        (midtones, tone_midtones, midtones.start, midtones.width),
        (highlights, tone_highlights, highlights.start, highlights.width),
        (whites, tone_whites, whites_start, whites_end - whites_start),
        (shadows, tone_shadows, shadows.start, shadows.width),
        (blacks, tone_blacks, blacks_start, blacks_start - blacks_end),
    )
    offsets = (*(deviation - 1.0 for zone in (blacks, shadows, midtones, highlights, whites) for deviation in (zone.master, *zone.rgb)), contrast - 1.0)
    total = reduce(lambda held, offset: math("MULTIPLY_ADD", offset, offset, held), offsets[1:], offsets[0] * offsets[0])

    def graded(index: int, value: Expr) -> Expr:
        steps = ((group, adjustment, low, extent) for zone, group, low, extent in placed_zones for adjustment in (zone.rgb[index], zone.master))
        return tone_contrast(reduce(lambda held, step: step[0](held, *step[1:]), steps, value), contrast)

    def returned(entering: Expr) -> Outcome[Expr]:
        return logarithmic(PyOpenColorIO.TRANSFORM_DIR_INVERSE, rgba(*starmap(graded, enumerate((entering["Red"], entering["Green"], entering["Blue"])))))

    return logarithmic(PyOpenColorIO.TRANSFORM_DIR_FORWARD, color).bind(returned).map(lambda linear: switched(total > 0.0, linear, vector("MINIMUM", linear, (65504.0, 65504.0, 65504.0))))


# --- [GAMUT_AND_PQ]


def gamut_compression(color: Expr, *, limits: tuple[Expr, Expr, Expr], thresholds: tuple[Expr, Expr, Expr], power: Expr) -> Expr:
    """`FixedFunctionTransform` `FIXED_FUNCTION_ACES_GAMUT_COMP_13` with bounded powers and a defined zero-achromatic case."""
    channels = (color["Red"], color["Green"], color["Blue"])
    achromatic = math("MAXIMUM", math("MAXIMUM", channels[0], channels[1]), channels[2])
    sign, inverse = math("SIGN", achromatic), 1.0 / power

    def channel(value: Expr, bound: Expr, floor: Expr) -> Expr:
        headroom = 1.0 - floor
        scale = headroom / (1.0 - (headroom / (bound - floor)) ** power) ** inverse
        distance = sign - value / abs(achromatic)
        excess = math("MAXIMUM", distance - floor, 0.0)
        lower = math("MINIMUM", excess, scale)
        pulled = math("MINIMUM", distance, floor) + lower / (1.0 + (lower / math("MAXIMUM", excess, scale)) ** power) ** inverse
        return where(floor < distance, achromatic * (1.0 - sign * pulled), where(abs(sign), value, 0.0))

    return rgba(*map(channel, channels, limits, thresholds))


def st2084(values: Expr, direction: PyOpenColorIO.TransformDirection) -> Expr:
    """SMPTE ST.2084:2014 encoding of luminance shares of its 10000 nit peak using `rasm.imaging.color.colorimetry.ST2084_CONSTANTS`."""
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


# --- [LATTICES_AND_CURVES]


@grouped(kind=bpy.types.CompositorNodeTree, key=Some("grades_tetrahedral"))
def tetrahedral(encoded: Annotated[Expr, bpy.types.NodeSocketVector], tile: Annotated[Expr, bpy.types.NodeSocketColor], size: Expr | float) -> Mapping[Key, Expr]:
    """Tetrahedral interpolation of a packed table tile at encoded coordinates over the table's cube size."""
    limit = size - 1.0
    limits = xyz(limit, limit, limit)
    index = vector("MINIMUM", vector("MAXIMUM", (0.0, 0.0, 0.0), encoded * limits), limits)
    base = vector("FLOOR", index)
    fraction = index - base
    red, green, blue = fraction["X"], fraction["Y"], fraction["Z"]
    ordered = (red > green, green > blue, red > blue)
    unordered = tuple(1.0 - order for order in ordered)
    largest = (ordered[0] * ordered[2], unordered[0] * ordered[1])
    smallest = (unordered[0] * unordered[2], ordered[0] * ordered[1])
    toward, away = xyz(*largest, 1.0 - (largest[0] + largest[1])), xyz(*smallest, 1.0 - (smallest[0] + smallest[1]))
    high, low = vector("DOT_PRODUCT", fraction, toward), vector("DOT_PRODUCT", fraction, away)
    middle = vector("DOT_PRODUCT", fraction, (1.0, 1.0, 1.0)) - high - low
    opposite = vector("ADD", base, (1.0, 1.0, 1.0))
    reciprocal = 1.0 / size
    square = reciprocal * reciprocal
    cells: tuple[tuple[Expr | float, ...], ...] = (
        (square, reciprocal, 0.0, square * 0.5),
        (0.0, 0.0, -reciprocal, math("MULTIPLY_ADD", reciprocal, -0.5, 1.0)),
        (0.0, 0.0, 0.0, 1.0),
        (0.0, 0.0, 0.0, 1.0),
    )
    addressing = matrix({(row, column): cell for row, row_cells in enumerate(cells, 1) for column, cell in enumerate(row_cells, 1)})
    vertices = (base, vector("MINIMUM", base + toward, limits), vector("MINIMUM", opposite - away, limits), vector("MINIMUM", opposite, limits))

    def lookup(vertex: Expr, weight: Expr) -> Expr:
        mapped = Expr(
            kind=bpy.types.CompositorNodeMapUV,
            inputs=(("Image", tile), ("UV", transformed(vertex, addressing)), ("Interpolation", "Nearest"), ("Extension X", "Extend"), ("Extension Y", "Extend")),
            socket="Image",
            socket_type=bpy.types.NodeSocketColor,
        )
        return vector("SCALE", mapped, weight)

    terms = tuple(map(lookup, vertices, (1.0 - high, high - middle, middle - low, low)))
    return {"color": sum(terms[1:], terms[0])}


def tabled(key: Key, name: str, lattice: Lattice, plane: NDArray[numpy.float32], source: Expr, config: PyOpenColorIO.Config) -> Outcome[Expr]:
    """Samples packed outputs at lattice-encoded coordinates."""
    match lattice.shaper:
        case Uniform(low=low, high=high):
            scale = max(abs(low), abs(high))
            encoded = vector("DIVIDE", vector("SUBTRACT", vector("DIVIDE", source, (scale,) * 3), (low / scale,) * 3), (high / scale - low / scale,) * 3)
        case Logarithmic(low=low, span=span):
            tiny = float(numpy.finfo(numpy.float32).tiny)
            encoded = xyz(*(math("MULTIPLY_ADD", math("LOGARITHM", math("MAXIMUM", source[axis] + 2.0**low, tiny), 2.0), 1.0 / span, -low / span) for axis in AXES))
        case Rational():
            positive = vector("MAXIMUM", source, (0.0,) * 3)
            encoded = positive / (positive + (1.0,) * 3)

    def sampled_table(data: str) -> Expr:
        image = Generated(ownership=TILES, content=content_hash(Lattice, lattice, arrays=(plane,)), name=name, plane=lambda: Ok(Some(plane)), tag=Tag(space=Some(data)))
        return tetrahedral(encoded, Expr(kind=bpy.types.CompositorNodeImage, content=Some(image), socket="Image", socket_type=bpy.types.NodeSocketColor).keyed(key), float(lattice.size))

    return space_item(config, PyOpenColorIO.ROLE_DATA).map(sampled_table)


def latticed(key: Key, name: str, config: PyOpenColorIO.Config, transform_op: PyOpenColorIO.Transform, lattice: Lattice, source: Expr) -> Outcome[Expr]:
    """Samples a transform with no node form at the lattice's nodes into a tetrahedral table of the straight RGB source."""
    return lattice.samples().bind(lambda samples: converted(config, transform_op, samples)).bind(lambda plane: tabled(key, name, lattice, plane, source, config))


def suffixed(key: Key, name: str, config: PyOpenColorIO.Config, transform_op: PyOpenColorIO.Transform, source: Expr) -> Outcome[tuple[PyOpenColorIO.GroupTransform, Expr]]:
    """Tables a transform from its first 3D table on at that table's own lattice."""
    return cube_split(config, transform_op).bind(lambda parts: parts[1].map(lambda found: tabled(key, name, *found, source, config)).default_value(Ok(source)).map(lambda table: (parts[0], table)))


def curved(config: PyOpenColorIO.Config, transform_op: PyOpenColorIO.Transform, domain: tuple[float, float], count: int = 257) -> Outcome[tuple[Points, Points, Points]]:
    """Samples a channel-separable transform's unoptimized processor on a grey ramp over `domain` into one curve table per RGB channel."""
    ramp = numpy.linspace(*domain, count, dtype=numpy.float32)

    def tables(plane: NDArray[numpy.float32]) -> tuple[Points, Points, Points]:
        inputs = tuple(map(float, ramp))
        red, green, blue = (tuple(zip(inputs, map(float, channel))) for channel in plane[0].T)
        return red, green, blue

    return (
        processor(config, transform_op).map(lambda built_proc: applied(built_proc.getOptimizedCPUProcessor(PyOpenColorIO.OPTIMIZATION_NONE), numpy.repeat(ramp[None, :, None], 3, axis=2))).map(tables)
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "AXES",
    "COLOR_INPUT",
    "COLOR_RESULT",
    "MATRIX",
    "TILES",
    "ColorBalanceType",
    "GlareQuality",
    "GlareType",
    "Zone",
    "cdl",
    "color_balance",
    "convert_to_display",
    "converted_color",
    "curved",
    "eetf",
    "extreme",
    "from_ycc",
    "gamut_compression",
    "glare",
    "hsy",
    "interop_item",
    "latticed",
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
    "suffixed",
    "tabled",
    "tetrahedral",
    "tone",
    "with_alpha",
    "ycc",
]
