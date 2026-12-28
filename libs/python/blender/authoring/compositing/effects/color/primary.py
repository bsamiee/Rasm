"""Primary grade of a picture: its balance, contrast and saturation, its shadows and highlights apart, and its channels mixed."""

from enum import auto, StrEnum
from functools import partial, reduce
from itertools import accumulate, starmap
from math import log2
from typing import Annotated, ClassVar, Final, override

import bpy
from expression import Ok
import msgspec
import numpy
import PyOpenColorIO

from rasm.compositing.color.transforms import AXES, color_balance, converted_color, logarithmic, matrixed, saturated
from rasm.compositing.color.working_space import Unmanaged
from rasm.compositing.effects.declaration import CompositorEffect, CompositorRecord, Mix, Start
from rasm.compositing.effects.entries import PlacedEffect
from rasm.compositing.effects.graphs import GraphInputs
from rasm.compositing.operations.masks import luminance
from rasm.compositing.panels.viewers import measuring
from rasm.image_data.color import ColorspaceName
from rasm.nodes.expressions.conditions import menu_switch, switch, where
from rasm.nodes.expressions.values import combine_color, combine_xyz, Expr, Input, math, vector_math
from rasm.nodes.groups.definitions import node_group
from rasm.nodes.interfaces.items import MenuItem
from rasm.nodes.interfaces.sockets import Fixed, NodeInput
from rasm.rasters.analysis.metering import Extent, Samples
from rasm.rasters.color.colorimetry import WhitePoint
from rasm.rasters.color.processors import converted, GRAY, Stops
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import combined, Fault, Outcome, Reason
from rasm.records.fields import NonNegative

# --- [TYPES] ----------------------------------------------------------------------------

type Triple = tuple[float, float, float]

# --- [AMOUNTS]


class Amount(msgspec.Struct, frozen=True, kw_only=True):
    """Amount of an adjustment, a color setting it apart per channel."""

    color: Annotated[Input[Triple], msgspec.Meta(description="Amount per channel, even at white", extra={"color": True})] = (1.0, 1.0, 1.0)


class Shift(Amount, frozen=True, kw_only=True):
    """Value added to each channel."""

    master: Annotated[Input[float], msgspec.Meta(description="Value added to every channel", extra={"usual": (-0.1, 0.1)})] = 0.0

    @property
    def rgb(self) -> Expr:
        """Value added per channel, the color counting by its distance from white."""
        return vector_math("ADD", vector_math("SUBTRACT", self.color, (1.0, 1.0, 1.0)), self.master)


class Strength(Amount, frozen=True, kw_only=True):
    """Strength of each channel."""

    master: Annotated[Input[float], msgspec.Meta(ge=0.01, description="Strength of every channel, unchanged at 1", extra={"usual": (0.5, 1.5)})] = 1.0

    @property
    def rgb(self) -> Expr:
        """Strength per channel."""
        return vector_math("SCALE", self.color, self.master)


class Gain(Amount, frozen=True, kw_only=True):
    """Light of each channel."""

    stops: Annotated[Input[Stops], msgspec.Meta(description="Light of every channel in stops", extra={"usual": (-2.0, 2.0)})] = 0.0

    @property
    def rgb(self) -> Expr:
        """Factor per channel."""
        return vector_math("SCALE", self.color, math("POWER", 2.0, self.stops))


class Contrast(Strength, frozen=True, kw_only=True):
    """Contrast about a tone that stays in place."""

    pivot: Annotated[Input[float], msgspec.Meta(description="Tone that stays in place, from middle gray in stops of light or in log values", extra={"usual": (-2.0, 2.0)})] = 0.0


# --- [PRIMARIES]


class Linear(msgspec.Struct, frozen=True, kw_only=True):
    """Offset, gain and contrast of scene light."""

    offset: Shift = Shift()
    gain: Gain = Gain()
    contrast: Contrast = Contrast()
    saturation: Annotated[Input[NonNegative], msgspec.Meta(description="Color intensity, gray at 0", extra={"usual": (0.0, 2.0)})] = 1.0

    def __call__(self, light: Expr, /) -> Expr:
        """`GradingPrimaryTransform` in `GRADING_LIN` style."""
        lit = vector_math("MULTIPLY", vector_math("ADD", light, self.offset.rgb), self.gain.rgb)
        center = math("MULTIPLY", math("POWER", 2.0, self.contrast.pivot), GRAY)
        turned = vector_math("SCALE", vector_math("POWER", vector_math("DIVIDE", vector_math("ABSOLUTE", lit), combine_xyz(center, center, center)), self.contrast.rgb), center)
        return saturated(vector_math("MULTIPLY", vector_math("SIGN", lit), turned), self.saturation)


class Log(msgspec.Struct, frozen=True, kw_only=True):
    """Brightness, contrast and gamma of log values."""

    brightness: Shift = Shift()
    contrast: Contrast = Contrast()
    gamma: Strength = Strength()
    black: Annotated[Input[float], msgspec.Meta(description="Log value gamma leaves in place at the dark end")] = 0.0
    white: Annotated[Input[float], msgspec.Meta(description="Log value gamma leaves in place at the bright end")] = 1.0
    saturation: Annotated[Input[NonNegative], msgspec.Meta(description="Color intensity, gray at 0", extra={"usual": (0.0, 2.0)})] = 1.0

    def __call__(self, values: Expr, gray: float, /) -> Expr:
        """`GradingPrimaryTransform` in `GRADING_LOG` style, contrast turning about middle gray's own log value and brightness given in log values."""
        pivot = math("ADD", self.contrast.pivot, gray)
        turned = vector_math("MULTIPLY_ADD", vector_math("ADD", values, self.brightness.rgb) - pivot, self.contrast.rgb, pivot)
        return saturated(bent(turned, self.gamma.rgb, self.black, self.white), self.saturation)


class LiftGammaGain(msgspec.Struct, frozen=True, kw_only=True):
    """Lift for the shadows, gamma for the midtones and gain for the highlights of display or log values."""

    lift: Shift = Shift()
    gamma: Strength = Strength()
    gain: Strength = Strength()
    offset: Shift = Shift()
    black: Annotated[Input[float], msgspec.Meta(description="Value gain and gamma leave in place")] = 0.0
    white: Annotated[Input[float], msgspec.Meta(description="Value lift and gamma leave in place")] = 1.0
    saturation: Annotated[Input[NonNegative], msgspec.Meta(description="Color intensity, gray at 0", extra={"usual": (0.0, 2.0)})] = 1.0

    def __call__(self, values: Expr, /) -> Expr:
        """`GradingPrimaryTransform` in `GRADING_VIDEO` style."""
        raised = vector_math("SUBTRACT", self.lift.rgb, self.black)
        slope = math("SUBTRACT", self.white, self.black) / vector_math("ADD", vector_math("DIVIDE", self.white, self.gain.rgb), raised)
        lined = vector_math("MULTIPLY_ADD", vector_math("ADD", values, self.offset.rgb) + raised, slope, self.black)
        return saturated(bent(lined, self.gamma.rgb, self.black, self.white), self.saturation)


# --- [ZONES]


class Zone(msgspec.Struct, frozen=True, kw_only=True):
    """Tonal range with an adjustment of its own, placed in stops from middle gray."""

    reach: ClassVar[float] = 0.9
    color: Annotated[Input[Triple], msgspec.Meta(description="Brightness per channel, unchanged at white, darkest at black and brightest at twice white", extra={"color": True})] = (1.0, 1.0, 1.0)
    master: Annotated[Input[float], msgspec.Meta(ge=0.1, le=1.9, description="Brightness of the range, unchanged at 1")] = 1.0
    start: Annotated[Input[Stops], msgspec.Meta(description="Stops from middle gray where the range starts, or the center of the midtones")]
    width: Annotated[Input[float], msgspec.Meta(ge=0.01, description="Stops the range spans")]

    @property
    def adjustments(self) -> tuple[Expr, Expr, Expr]:
        """Adjustment of each channel."""
        tint = vector_math("MULTIPLY_ADD", self.color, (self.reach,) * 3, (1.0 - self.reach,) * 3)
        return tint["X"], tint["Y"], tint["Z"]


# --- [EFFECTS]


class Style(StrEnum):
    """Controls a primary grade offers, valued by the panel holding them."""

    LINEAR = auto()
    LOG = auto()
    LIFT_GAMMA_GAIN = auto()


class PrimaryGrade(CompositorRecord, frozen=True, kw_only=True):
    """Balances and shapes the whole picture, on scene light, in log, or with lift, gamma and gain."""

    style: Annotated[Input[Style], msgspec.Meta(description="Controls the grade uses")] = Style.LINEAR
    space: Annotated[ColorspaceName, Fixed] = PyOpenColorIO.ROLE_COLOR_TIMING
    linear: Linear = Linear()
    log: Annotated[Log, Unmanaged] = Log()
    lift_gamma_gain: Annotated[LiftGammaGain, Unmanaged] = LiftGammaGain()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Grades scene light directly, and log, lift, gamma and gain in the grading space."""
        config, working = inputs.config, PyOpenColorIO.ROLE_SCENE_LINEAR
        entering = PyOpenColorIO.ColorSpaceTransform(src=working, dst=self.space)
        gray = converted(config, entering, numpy.full((1, 3), GRAY, dtype=numpy.float32)).map(lambda found: float(found[0, 1]))

        def graded(encoded: Expr, middle: float) -> Outcome[Expr]:
            return combined(
                converted_color("log_result", config, self.space, working, self.log(encoded, middle)),
                converted_color("lift_gamma_gain_result", config, self.space, working, self.lift_gamma_gain(encoded)),
            ).map(lambda log, video: menu_switch(self.style, {MenuItem.of(Style.LINEAR): self.linear(inputs.color), MenuItem.of(Style.LOG): log, MenuItem.of(Style.LIFT_GAMMA_GAIN): video}))

        return combined(converted_color("grading_space", config, working, self.space, inputs.color), gray).bind(graded)


class White(msgspec.Struct, frozen=True, kw_only=True):
    """Color of a white light."""

    temperature: Annotated[
        Input[float],
        NodeInput(node=bpy.types.CompositorNodeColorBalance, input="Input Temperature"),
        msgspec.Meta(description="Candles near 2000, daylight near 6500, open shade above 8000", extra={"unit": "K", "usual": (3000.0, 9000.0)}),
    ] = 6500.0
    tint: Annotated[Input[float], NodeInput(node=bpy.types.CompositorNodeColorBalance, input="Input Tint"), msgspec.Meta(description="Greener above 10, more magenta below, daylight at 10")] = 10.0


class WhiteBalance(CompositorRecord, frozen=True, kw_only=True):
    """Turns the light a picture was lit by into another, so that white looks white."""

    source: Annotated[White, msgspec.Meta(description="Light in the picture. A higher temperature warms the result")] = White()
    target: Annotated[White, msgspec.Meta(description="Light the result shows")] = White()

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Adapts one white to the other through the Bradford cone response."""
        whites = {"Input Temperature": self.source.temperature, "Input Tint": self.source.tint, "Output Temperature": self.target.temperature, "Output Tint": self.target.tint}
        return Ok(color_balance(inputs.color, "White Point", inputs=whites))


class Saturation(CompositorRecord, frozen=True, kw_only=True):
    """Strengthens or weakens colors without changing their brightness."""

    saturation: Annotated[Input[NonNegative], msgspec.Meta(description="Intensity of every color, gray at 0 and unchanged at 1", extra={"usual": (0.0, 2.0)})] = 1.0
    vibrance: Annotated[Input[float], msgspec.Meta(ge=-1.0, le=1.0, description="More color where there is little of it, or less where there is much")] = 0.0

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        """Moves each color along its line to the gray of the same luminance."""
        color = inputs.color
        red, green, blue = (color[axis] for axis in AXES)
        muted = math("MAXIMUM", math("MINIMUM", math("MINIMUM", red, green), blue), 0.0) / math("MAXIMUM", math("MAXIMUM", red, green), blue)
        vivid = 1.0 - muted
        weight = switch(math("GREATER_THAN", self.vibrance, 0.0), vivid * vivid * 0.5, muted * muted)
        factor = math("MULTIPLY_ADD", self.vibrance, weight, 1.0) * self.saturation
        return luminance(inputs.config, color).map(lambda level: vector_math("MULTIPLY_ADD", vector_math("SUBTRACT", color, level), factor, level))


NEUTRAL: Final = PyOpenColorIO.GradingTone(PyOpenColorIO.GRADING_LIN)


class TonalZones(CompositorRecord, frozen=True, kw_only=True):
    """Brightens, darkens and tints blacks, shadows, midtones, highlights and whites apart from each other."""

    contrast: Annotated[Input[float], msgspec.Meta(ge=0.01, le=1.99, description="Contrast about middle gray that rolls off toward black and white, unchanged at 1", extra={"usual": (0.5, 1.5)})] = 1.0
    blacks: Zone = Zone(start=NEUTRAL.blacks.start, width=NEUTRAL.blacks.width)
    shadows: Zone = Zone(start=NEUTRAL.shadows.start, width=NEUTRAL.shadows.start - NEUTRAL.shadows.width)
    midtones: Zone = Zone(start=NEUTRAL.midtones.start, width=NEUTRAL.midtones.width)
    highlights: Zone = Zone(start=NEUTRAL.highlights.start, width=NEUTRAL.highlights.width - NEUTRAL.highlights.start)
    whites: Zone = Zone(start=NEUTRAL.whites.start, width=NEUTRAL.whites.width)

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        return tone(inputs.color, blacks=self.blacks, shadows=self.shadows, midtones=self.midtones, highlights=self.highlights, whites=self.whites, contrast=self.contrast)


class ChannelMixer(CompositorRecord, frozen=True, kw_only=True):
    """Builds each channel from shares of red, green and blue, negative shares included."""

    red: Annotated[Input[tuple[float, float, float]], msgspec.Meta(description="Shares of red, green and blue in the red channel")] = (1.0, 0.0, 0.0)
    green: Annotated[Input[tuple[float, float, float]], msgspec.Meta(description="Shares of red, green and blue in the green channel")] = (0.0, 1.0, 0.0)
    blue: Annotated[Input[tuple[float, float, float]], msgspec.Meta(description="Shares of red, green and blue in the blue channel")] = (0.0, 0.0, 1.0)
    offset: Annotated[Input[tuple[float, float, float]], msgspec.Meta(description="Light added to the red, green and blue channels")] = (0.0, 0.0, 0.0)

    @override
    def graph(self, inputs: GraphInputs, /) -> Outcome[Expr]:
        return Ok(matrixed(inputs.color, (self.red, self.green, self.blue), self.offset))


# --- [OPERATIONS] -----------------------------------------------------------------------


def bent(values: Expr, gamma: Expr, black: Input, white: Input, /) -> Expr:
    """Raises values to one over gamma between a black and a white that stay in place, mirrored below black."""
    span = math("SUBTRACT", white, black)
    share = vector_math("DIVIDE", vector_math("SUBTRACT", values, black), span)
    return vector_math("MULTIPLY_ADD", vector_math("MULTIPLY", vector_math("SIGN", share), vector_math("POWER", vector_math("ABSOLUTE", share), 1.0 / gamma)), span, black)


def tone(color: Expr, *, blacks: Zone, shadows: Zone, midtones: Zone, highlights: Zone, whites: Zone, contrast: Input[float]) -> Outcome[Expr]:
    """`GradingToneTransform` in `GRADING_LIN` style on OCIO's log stop axis: zone chain per channel with master placement, then S-contrast."""
    zones = tuple((zone.master, zone.adjustments) for zone in (midtones, highlights, whites, shadows, blacks))
    whites_start, whites_end = (tone_highlights(edge, highlights.master, highlights.start, highlights.width) for edge in (whites.start, math("ADD", whites.start, whites.width)))
    blacks_start, blacks_end = (tone_shadows(edge, shadows.master, shadows.start, shadows.width) for edge in (blacks.start, math("SUBTRACT", blacks.start, blacks.width)))
    curves = (
        (tone_midtones, midtones.start, midtones.width),
        (tone_highlights, highlights.start, highlights.width),
        (tone_whites, whites_start, whites_end - whites_start),
        (tone_shadows, shadows.start, shadows.width),
        (tone_blacks, blacks_start, blacks_start - blacks_end),
    )
    offsets = (math("SUBTRACT", amount, 1.0) for amount in (*(amount for master, channels in zones for amount in (master, *channels)), contrast))
    total = reduce(lambda held, offset: math("MULTIPLY_ADD", offset, offset, held), offsets, 0.0)

    def graded(index: int, value: Expr) -> Expr:
        steps = ((curve, amount, low, extent) for (master, channels), (curve, low, extent) in zip(zones, curves, strict=True) for amount in (channels[index], master))
        return tone_contrast(reduce(lambda held, step: step[0](held, *step[1:]), steps, value), contrast)

    def returned(entering: Expr) -> Outcome[Expr]:
        return logarithmic(PyOpenColorIO.TRANSFORM_DIR_INVERSE, combine_color(*starmap(graded, enumerate((entering["Red"], entering["Green"], entering["Blue"])))))

    return (
        logarithmic(PyOpenColorIO.TRANSFORM_DIR_FORWARD, color)
        .bind(returned)
        .map(lambda linear: switch(math("GREATER_THAN", total, 0.0), linear, vector_math("MINIMUM", linear, (65504.0, 65504.0, 65504.0))))
    )


@node_group(bpy.types.CompositorNodeTree, key="grades_segment")
def tone_segment(value: Expr | float, start: Expr | float, end: Expr | float, level: Expr | float, start_slope: Expr | float, end_slope: Expr | float) -> Expr:
    """Quadratic piece with linear slope between endpoints."""
    run = value - start
    return math("MULTIPLY_ADD", run, math("MULTIPLY_ADD", run / (end - start) * 0.5, end_slope - start_slope, start_slope), level)


@node_group(bpy.types.CompositorNodeTree, key="grades_inverse")
def tone_inverse(value: Input[float], start: Input[float], end: Input[float], level: Input[float], start_slope: Expr | float, end_slope: Expr | float) -> Expr:
    """Stable root of quadratic piece."""
    span, constant = end - start, level - value
    linear = start_slope * span
    root = math("SQRT", math("MULTIPLY_ADD", (end_slope - start_slope) * span * constant, -2.0, linear * linear))
    return math("MULTIPLY_ADD", constant * -2.0 / (root + linear), span, start)


@node_group(bpy.types.CompositorNodeTree, key="grades_pivot")
def tone_pivot(value: Input[float], low: Expr, high: Expr, low_slope: Expr | float, high_slope: Expr | float, reverse: Expr) -> Expr:
    """Forward and inverse quadratic pairs joined at pivot midpoint."""
    middle, knee = math("MULTIPLY_ADD", high - low, 0.5, low), math("MULTIPLY_ADD", low_slope + high_slope, -0.5, 2.0)
    crest = tone_segment(middle, low, middle, low, low_slope, knee)
    below, above, under, within = value - low, value - high, value < low, value < high
    rising = where(value < middle, tone_segment(value, low, middle, low, low_slope, knee), tone_segment(value, middle, high, crest, knee, high_slope))
    falling = where(value < crest, tone_inverse(value, low, middle, low, low_slope, knee), tone_inverse(value, middle, high, crest, knee, high_slope))
    forward = where(within, where(under, math("MULTIPLY_ADD", below, low_slope, low), rising), math("MULTIPLY_ADD", above, high_slope, high))
    return switch(reverse, forward, where(within, where(under, below / low_slope + low, falling), above / high_slope + high))


@node_group(bpy.types.CompositorNodeTree, key="grades_slope")
def tone_slope(adjustment: Input[float]) -> Expr:
    """OCIO end slope symmetric about adjustment one."""
    return math("MAXIMUM", 1.0 - abs(adjustment - 1.0), 0.01)


@node_group(bpy.types.CompositorNodeTree, key="grades_highlights")
def tone_highlights(value: Input[float], adjustment: Input[float], start: Input[float], width: Input[float]) -> Expr:
    """Highlight pivot pair with minimum gap."""
    pivot = math("ADD", start, width)
    return tone_pivot(value, math("MINIMUM", start, pivot - 0.01), pivot, 1.0, tone_slope(adjustment), math("LESS_THAN", adjustment, 1.0))


@node_group(bpy.types.CompositorNodeTree, key="grades_shadows")
def tone_shadows(value: Input[float], adjustment: Input[float], start: Input[float], width: Input[float]) -> Expr:
    """Shadow pivot pair with minimum gap."""
    pivot = math("SUBTRACT", start, width)
    return tone_pivot(value, pivot, math("MAXIMUM", start, pivot + 0.01), tone_slope(adjustment), 1.0, math("GREATER_THAN", adjustment, 1.0))


@node_group(bpy.types.CompositorNodeTree, key="grades_midtones")
def tone_midtones(value: Expr, adjustment: Input[float], start: Input[float], width: Input[float]) -> Expr:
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
    slopes: tuple[Expr | float, ...] = (1.0, switch(upper, math("MULTIPLY_ADD", swing, 0.4, 1.0), rise), swing + 1.0, 1.0 - swing, switch(upper, fall, math("MULTIPLY_ADD", swing, -0.4, 1.0)), 1.0)
    spans = tuple(zip(knots, knots[1:], slopes, slopes[1:]))
    levels = tuple(accumulate(spans, lambda level, span: tone_segment(span[1], span[0], span[1], level, span[2], span[3]), initial=low))
    pieces = tuple(tone_segment(value, left, right, level, entering, leaving) for (left, right, entering, leaving), level in zip(spans, levels[:-1], strict=True))
    picked = reduce(lambda previous, step: where(value < step[0], previous, step[1]), zip(knots[1:-1], pieces[1:]), pieces[0])
    return where(value < high, where(value < low, value, picked), value - high + levels[-1])


@node_group(bpy.types.CompositorNodeTree, key="grades_whites")
def tone_whites(value: Expr, adjustment: Input[float], start: Input[float], width: Input[float]) -> Expr:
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
    return switch(adjustment < 1.0, where(inside, where(under, value, back), quadratic), falling)


@node_group(bpy.types.CompositorNodeTree, key="grades_blacks")
def tone_blacks(value: Expr, adjustment: Input[float], start: Input[float], width: Input[float]) -> Expr:
    """Black compression and inverse expansion from shadow-derived start."""
    low, slope = start - width, tone_slope(adjustment)
    mean = slope + 1.0
    floor, gain, inside = start - mean * (width * 0.5), mean * 0.5, value < start
    falling = where(value < low, math("MULTIPLY_ADD", value - low, slope, floor), where(inside, tone_segment(value, low, start, floor, slope, 1.0), value))
    scaled = math("MULTIPLY_ADD", value - start, gain, start)
    inner = where(scaled < floor, (scaled - floor) / slope + low, tone_inverse(scaled, low, start, floor, slope, 1.0))
    return switch(adjustment > 1.0, where(inside, (inner - start) / gain + start, value), falling)


@node_group(bpy.types.CompositorNodeTree, key="grades_contrast")
def tone_contrast(value: Expr, contrast: Input[float]) -> Expr:
    """S-contrast with independent positive and negative shoulders."""
    steep = 1.0 / math("MULTIPLY_ADD", math("MINIMUM", contrast, 1.99), -0.8125, 1.8125)
    gain = switch(contrast > 1.0, math("MULTIPLY_ADD", math("MAXIMUM", contrast, 0.01), 0.71875, 0.28125), steep)
    return where(value < 0.0, -tone_contrast_end(-value, gain, 5.5), tone_contrast_end(value, gain, 6.5))


@node_group(bpy.types.CompositorNodeTree, key="grades_contrast_end")
def tone_contrast_end(value: Expr, gain: Expr, limit: Expr | float) -> Expr:
    """Contrast shoulder, reflected for negative endpoint."""
    flat, level = 1.0 / gain, limit * 0.25
    first = flat * level
    least, doubled = (limit - first) * 0.3, limit / (gain + 1.0) * 2.0
    last = doubled - first
    wide, narrow, middle = limit < last, last - first < least, math("MULTIPLY_ADD", least, 0.5, first)
    start, end = switch(wide, first, doubled - limit), switch(wide, switch(narrow, last, first + least), limit)
    slope = switch(wide, switch(narrow, flat, (limit - gain * middle) / (limit - middle)), flat)
    tail = math("MULTIPLY_ADD", value - end, slope, tone_segment(end, start, end, level, gain, slope))
    return where(value < end, where(value < start, value * gain, tone_segment(value, start, end, level, gain, slope)), tail)


def auto_levels(placed: PlacedEffect[PrimaryGrade], file: ImageFile, /) -> Outcome[bool]:
    """Set offset and gain so that the darkest light in the picture turns black and the brightest white."""

    def leveled(held: PrimaryGrade, extent: Extent) -> PrimaryGrade:
        linear = msgspec.structs.replace(held.linear, offset=Shift(master=-extent.low), gain=Gain(stops=-log2(extent.white - extent.low)))
        return msgspec.structs.replace(held, style=Style.LINEAR, linear=linear)

    refused = partial(Fault.of, Reason.OUTSIDE, primary_grade.title, member="a picture with both darker and brighter light")
    return (
        Samples
        .of(PyOpenColorIO.GetCurrentConfig(), file.rgba(), working=file.colorspace)
        .bind(lambda samples: samples.extent().filter(lambda extent: extent.white > extent.low).to_result_with(refused))
        .bind(lambda extent: placed.change(lambda held: Ok(leveled(held, extent))))
    )


def sample_white(placed: PlacedEffect[WhiteBalance], file: ImageFile, /) -> Outcome[bool]:
    """Take the light in the picture from a spot that should be white or gray."""
    return (
        Samples
        .of(PyOpenColorIO.GetCurrentConfig(), file.rgba(), working=file.colorspace)
        .bind(
            lambda samples: (
                samples
                .mean()
                .bind(lambda mean: WhitePoint.of(samples.basis @ mean))
                .to_result_with(partial(Fault.of, Reason.OUTSIDE, white_balance.title, member="a spot that looks white or gray under its light"))
            )
        )
        .bind(lambda white: placed.change(lambda held: Ok(msgspec.structs.replace(held, source=White(temperature=white.temperature, tint=white.tint)))))
    )


# --- [COMPOSITION] ----------------------------------------------------------------------

primary_grade: Final = measuring(
    CompositorEffect(
        PrimaryGrade,
        mix=Mix.STRAIGHT,
        pointwise=True,
        synonyms=("primary", "primaries", "grade", "color correct", "lift gamma gain", "color wheels", "gain", "offset", "contrast", "pivot", "brightness", "gamma", "log"),
        main=(PrimaryGrade.linear, Linear.contrast, Contrast.master),
        starts=(Start(name="Levels", record=PrimaryGrade(), synonyms=("auto levels", "black point", "white point", "input levels", "stretch", "range")),),
    ),
    auto_levels,
    icon="SEQ_HISTOGRAM",
)

white_balance: Final = measuring(
    CompositorEffect(
        WhiteBalance,
        mix=Mix.STRAIGHT,
        pointwise=True,
        synonyms=("white balance", "kelvin", "temperature", "tint", "warmth", "cool", "chromatic adaptation", "bradford"),
        main=(WhiteBalance.source, White.temperature),
    ),
    sample_white,
    spot=True,
)

saturation: Final = CompositorEffect(
    Saturation, mix=Mix.STRAIGHT, pointwise=True, synonyms=("saturation", "vibrance", "chroma", "desaturate", "monochrome", "black and white", "vivid", "muted"), main=(Saturation.saturation,)
)

tonal_zones: Final = CompositorEffect(
    TonalZones,
    mix=Mix.STRAIGHT,
    pointwise=True,
    synonyms=("zones", "blacks", "shadows", "midtones", "highlights", "whites", "contrast", "s-curve", "tonal", "hdr wheels", "grading tone"),
    main=(TonalZones.contrast,),
)

channel_mixer: Final = CompositorEffect(ChannelMixer, mix=Mix.STRAIGHT, pointwise=True, synonyms=("channel mixer", "matrix", "rgb mixer", "infrared", "calibration", "primaries"))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "ChannelMixer",
    "Contrast",
    "Gain",
    "LiftGammaGain",
    "Linear",
    "Log",
    "PrimaryGrade",
    "Saturation",
    "Shift",
    "Strength",
    "Style",
    "TonalZones",
    "White",
    "WhiteBalance",
    "Zone",
    "channel_mixer",
    "primary_grade",
    "saturation",
    "tonal_zones",
    "tone",
    "white_balance",
]
