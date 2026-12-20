"""OCIO grading tone transforms in Blender node expressions."""

from functools import reduce
from itertools import accumulate, starmap

import bpy
from expression import Some
import msgspec
import PyOpenColorIO

from rasm.compositing.color.transforms import logarithmic
from rasm.nodes.expressions.choices import switched, where
from rasm.nodes.expressions.terms import Expr, math, rgba, vector
from rasm.nodes.graphs.groups import grouped
from rasm.records.faults import Outcome

# --- [MODELS] ---------------------------------------------------------------------------


class Zone(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """One `GradingRGBMSW` zone of `GradingToneTransform` as node terms: channel adjustments, master adjustment, start, and width in stops."""

    rgb: tuple[Expr, Expr, Expr]
    master: Expr
    start: Expr
    width: Expr


# --- [OPERATIONS] -----------------------------------------------------------------------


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
    levels = tuple(accumulate(spans, lambda level, span: tone_segment(span[1], span[0], span[1], level, span[2], span[3]), initial=low))
    pieces = tuple(tone_segment(value, left, right, level, entering, leaving) for (left, right, entering, leaving), level in zip(spans, levels[:-1], strict=True))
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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Zone", "tone"]
