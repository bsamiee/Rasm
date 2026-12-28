"""OpenColorIO transforms computed by compositor nodes."""

from collections.abc import Callable, Iterable, Iterator
from functools import partial, reduce
from itertools import groupby
from math import log

import bpy
from expression import Ok, Some
import numpy
import PyOpenColorIO

from rasm.compositing.color.luts import curved, latticed
from rasm.compositing.color.transforms import AXES, cdl, gamut_compression
from rasm.nodes.expressions.conditions import where
from rasm.nodes.expressions.matrices import combine_matrix, transform_point
from rasm.nodes.expressions.values import clamp, combine_xyz, Expr, math, positive, vector_math
from rasm.nodes.interfaces.controls import item_key
from rasm.nodes.settings.curves import CurvePoints, Points
from rasm.rasters.color.lattices import Lattice, Rational
from rasm.rasters.color.processors import optimized_group, processor
from rasm.records.faults import Outcome
from rasm.records.fields import Identifier

# --- [OPERATIONS] -----------------------------------------------------------------------


def transform_nodes(key: Identifier, name: str, config: PyOpenColorIO.Config, transform: PyOpenColorIO.Transform, color: Expr, *, size: int = Lattice().size) -> Outcome[Expr]:
    """Applies a transform to straight RGB through its optimized operations in order.

    Matrices, ranges, logarithms, exponents, CDLs, ACES gamut compression, 1D curves and 3D tables
    each take the nodes that compute them. Any other run of operations is sampled over nonnegative
    light into one table of `size` nodes along each axis.

    Returns:
        Transformed RGB, or the fault of the transform or table that failed to build.
    """

    def runs(operations: Iterable[PyOpenColorIO.Transform]) -> Iterator[tuple[int, tuple[PyOpenColorIO.Transform, ...]]]:
        def alone(item: tuple[int, PyOpenColorIO.Transform]) -> int | None:
            index, operation = item
            return index if isinstance(operation, PyOpenColorIO.Lut3DTransform) or operation_nodes(config, operation) is not None else None

        return enumerate(tuple(operation for _, operation in held) for _, held in groupby(enumerate(operations), key=alone))

    def computed(held: Outcome[Expr], run: tuple[int, tuple[PyOpenColorIO.Transform, ...]]) -> Outcome[Expr]:
        index, operations = run
        nodes = operation_nodes(config, operations[0])
        match operations:
            case (PyOpenColorIO.Lut3DTransform() as table,):
                lattice = Lattice(size=table.getGridSize())
            case _:
                lattice = Lattice(size=size, shaper=Rational())
        return held.bind(partial(latticed, item_key(key, index), name, config, PyOpenColorIO.GroupTransform(list(operations)), lattice) if nodes is None else nodes)

    return processor(config, transform).map(optimized_group).bind(lambda operations: reduce(computed, runs(operations), Ok(color)))


def operation_nodes(config: PyOpenColorIO.Config, operation: PyOpenColorIO.Transform) -> Callable[[Expr], Outcome[Expr]] | None:
    """Nodes of one compiled operation, None for an operation only a table can hold."""
    forward = operation.getDirection() == PyOpenColorIO.TRANSFORM_DIR_FORWARD
    match operation:
        case PyOpenColorIO.MatrixTransform() if forward:
            cells = numpy.column_stack((numpy.reshape(operation.getMatrix(), (4, 4))[:3, :3], operation.getOffset()[:3]))
            linear = combine_matrix({(row + 1, column + 1): float(cell) for (row, column), cell in numpy.ndenumerate(cells)})
            return lambda color: Ok(transform_point(color, linear))
        case PyOpenColorIO.RangeTransform() if forward:
            return lambda color: Ok(ranged(operation, color))
        case PyOpenColorIO.LogAffineTransform() | PyOpenColorIO.LogCameraTransform():
            return lambda color: Ok(logged(operation, color, forward=forward))
        case PyOpenColorIO.ExponentTransform():
            return lambda color: Ok(raised(operation, color, forward=forward))
        case PyOpenColorIO.ExponentWithLinearTransform() if operation.getNegativeStyle() == PyOpenColorIO.NEGATIVE_LINEAR:
            return lambda color: Ok(raised_from_line(operation, color, forward=forward))
        case PyOpenColorIO.CDLTransform() if forward and operation.getStyle() == PyOpenColorIO.CDL_NO_CLAMP:
            return lambda color: Ok(cdl(color, combine_xyz(*operation.getSlope()), combine_xyz(*operation.getOffset()), combine_xyz(*operation.getPower()), operation.getSat()))
        case PyOpenColorIO.FixedFunctionTransform() if forward and operation.getStyle() == PyOpenColorIO.FIXED_FUNCTION_ACES_GAMUT_COMP_13:
            cyan, magenta, yellow, cyan_threshold, magenta_threshold, yellow_threshold, power = operation.getParams()
            return lambda color: Ok(gamut_compression(color, limits=(cyan, magenta, yellow), thresholds=(cyan_threshold, magenta_threshold, yellow_threshold), power=power))
        case PyOpenColorIO.Lut1DTransform() if forward and not operation.getInputHalfDomain() and operation.getHueAdjust() == PyOpenColorIO.HUE_NONE:
            return lambda color: curved(config, operation, (0.0, 1.0)).map(partial(table_curves, color))
        case _:
            return None


def per_channel(color: Expr, response: Callable[[Expr, int], Expr]) -> Expr:
    """Joins the response of each channel, given its value and index."""
    return combine_xyz(*(response(color[axis], index) for index, axis in enumerate(AXES)))


def table_curves(color: Expr, maps: tuple[Points, Points, Points]) -> Expr:
    """Reads each channel from a sampled curve, its ends held outside the samples."""
    (low, _), (high, _) = maps[0][0], maps[0][-1]
    heights = tuple(height for points in maps for _, height in points)
    identity = ((min(0.0, *heights), min(0.0, *heights)), (max(1.0, *heights), max(1.0, *heights)))
    content = CurvePoints(maps=(*maps, identity), clip=(low, identity[0][1], high, identity[1][1]), extend="HORIZONTAL", tone="STANDARD")
    return Expr(kind=bpy.types.CompositorNodeCurveRGB, inputs=(("Image", color),), content=Some(content), socket="Image", socket_type=bpy.types.NodeSocketColor)


def ranged(operation: PyOpenColorIO.RangeTransform, color: Expr) -> Expr:
    """Fits an input range to an output range, held inside it unless the operation leaves values free."""
    entering = tuple(value for held, value in ((operation.hasMinInValue(), operation.getMinInValue()), (operation.hasMaxInValue(), operation.getMaxInValue())) if held)
    leaving = tuple(value for held, value in ((operation.hasMinOutValue(), operation.getMinOutValue()), (operation.hasMaxOutValue(), operation.getMaxOutValue())) if held)
    scale = (leaving[1] - leaving[0]) / (entering[1] - entering[0]) if len(entering) == 2 else 1.0
    fitted = vector_math("MULTIPLY_ADD", color, (scale,) * 3, (leaving[0] - scale * entering[0],) * 3)
    if operation.getStyle() == PyOpenColorIO.RANGE_NO_CLAMP:
        return fitted
    low = leaving[0] if operation.hasMinOutValue() else -float(numpy.finfo(numpy.float32).max)
    high = leaving[-1] if operation.hasMaxOutValue() else float(numpy.finfo(numpy.float32).max)
    return clamp(fitted, low, high)


def logged(operation: PyOpenColorIO.LogAffineTransform | PyOpenColorIO.LogCameraTransform, color: Expr, *, forward: bool) -> Expr:
    """Encodes light on a logarithmic scale, or decodes it, a camera curve running straight below its break."""
    base = operation.getBase()
    log_slope, log_offset, slope, offset = operation.getLogSideSlopeValue(), operation.getLogSideOffsetValue(), operation.getLinSideSlopeValue(), operation.getLinSideOffsetValue()
    tiny = float(numpy.finfo(numpy.float32).tiny)

    def encoded(value: Expr, at: int) -> Expr:
        argument = math("MAXIMUM", math("MULTIPLY_ADD", value, slope[at], offset[at]), tiny)
        return math("MULTIPLY_ADD", math("LOGARITHM", argument, base), log_slope[at], log_offset[at])

    def decoded(value: Expr, at: int) -> Expr:
        power = math("POWER", base, math("MULTIPLY_ADD", value, 1.0 / log_slope[at], -log_offset[at] / log_slope[at]))
        return math("MULTIPLY_ADD", power, 1.0 / slope[at], -offset[at] / slope[at])

    curve = encoded if forward else decoded
    match operation:
        case PyOpenColorIO.LogCameraTransform():
            breaks = operation.getLinSideBreakValue()
            arguments = tuple(slope[at] * breaks[at] + offset[at] for at in range(3))
            lines = operation.getLinearSlopeValue() if operation.isLinearSlopeValueSet() else [log_slope[at] * slope[at] / (arguments[at] * log(base)) for at in range(3)]
            ends = tuple(log_slope[at] * log(arguments[at], base) + log_offset[at] for at in range(3))
            shifts = tuple(ends[at] - lines[at] * breaks[at] for at in range(3))

            def broken(value: Expr, at: int) -> Expr:
                straight = math("MULTIPLY_ADD", value, lines[at], shifts[at]) if forward else math("MULTIPLY_ADD", value, 1.0 / lines[at], -shifts[at] / lines[at])
                return where(value < (breaks[at] if forward else ends[at]), straight, curve(value, at))

            return per_channel(color, broken)
        case _:
            return per_channel(color, curve)


def raised(operation: PyOpenColorIO.ExponentTransform, color: Expr, *, forward: bool) -> Expr:
    """Raises each channel to its exponent, negative light clamped, mirrored or passed as the operation states."""
    red, green, blue, _ = operation.getValue()
    exponents = (red, green, blue) if forward else (1.0 / red, 1.0 / green, 1.0 / blue)
    match operation.getNegativeStyle():
        case PyOpenColorIO.NEGATIVE_MIRROR:
            return vector_math("MULTIPLY", vector_math("SIGN", color), vector_math("POWER", vector_math("ABSOLUTE", color), exponents))
        case PyOpenColorIO.NEGATIVE_PASS_THRU:
            return vector_math("ADD", vector_math("POWER", positive(color), exponents), vector_math("MINIMUM", color, (0.0, 0.0, 0.0)))
        case _:
            return vector_math("POWER", positive(color), exponents)


def raised_from_line(operation: PyOpenColorIO.ExponentWithLinearTransform, color: Expr, *, forward: bool) -> Expr:
    """Raises each channel to its exponent above a straight run from zero, as sRGB and Rec.709 encode."""

    def response(value: Expr, at: int) -> Expr:
        gamma, offset = max(operation.getGamma()[at], 1.0 + 1e-6), max(operation.getOffset()[at], 1e-6)
        joint = (offset * gamma / ((gamma - 1.0) * (1.0 + offset))) ** gamma
        rise = joint * (gamma - 1.0) / offset
        if forward:
            power = math("POWER", math("MULTIPLY_ADD", value, 1.0 / (1.0 + offset), offset / (1.0 + offset)), gamma)
            return where(value < offset / (gamma - 1.0), value * rise, power)
        return where(value < joint, value / rise, math("MULTIPLY_ADD", math("POWER", value, 1.0 / gamma), 1.0 + offset, -offset))

    return per_channel(color, response)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["transform_nodes"]
