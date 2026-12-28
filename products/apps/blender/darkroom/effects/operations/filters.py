"""Neighborhoods, statistics, glare and blurs measured in lengths that hold at any picture size."""

from math import pi
from typing import Annotated, Literal

import bpy
import msgspec
from rasm.nodes.expressions.conditions import switch
from rasm.nodes.expressions.values import combine_xyz, Component, Expr, Input, math, mix, socket_type_of, vector_math
from rasm.nodes.expressions.zones import repeat_zone

from rasm.compositing.operations.coordinates import dimensions, FrameSpace, PixelGrid, shorter, uv_mapped
from rasm.compositing.operations.filters import convolve_psf, glare
from rasm.nodes.interfaces.sockets import NodeInput
from rasm.records.fields import NonNegative

# --- [TYPES] ----------------------------------------------------------------------------


class Highlights(msgspec.Struct, frozen=True, kw_only=True):
    """Bright parts an effect starts from."""

    threshold: Annotated[Input[NonNegative], NodeInput(node=bpy.types.CompositorNodeGlare, input="Highlights Threshold")] = 1.0
    smoothness: Annotated[Input[NonNegative], NodeInput(node=bpy.types.CompositorNodeGlare, input="Highlights Smoothness")] = 0.1


class Bracket(msgspec.Struct, frozen=True):
    """Range a percentile lies in."""

    low: Expr
    high: Expr


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [NEIGHBORHOODS]


def neighbor(grid: PixelGrid, image: Expr, step: tuple[int, int], /) -> Expr:
    """Reads the pixel a whole number of steps away, the edge pixel standing in for those outside."""
    return uv_mapped(image, grid.at((*map(float, step), 0.0), grid.inverse), interpolation="Nearest", extension=("Extend", "Extend"), socket_type=image.socket_type)


def antialiased(image: Expr, /) -> Expr:
    """Smooths the stairs of hard edges in a mask or a picture."""
    return Expr(kind=bpy.types.CompositorNodeAntiAliasing, inputs=(("Image", image),), socket="Image", socket_type=socket_type_of(image))


def gradient(height: Expr, frame: FrameSpace, span: Input[float], /) -> Expr:
    """Slope of a height image across and up, per greater frame side, measured over a span each way."""

    def read(point: Expr) -> Expr:
        return uv_mapped(height, frame.sampled(point / frame.extent), extension=("Extend", "Extend"), socket_type=bpy.types.NodeSocketFloat)

    return vector_math("SCALE", combine_xyz(*(read(frame.point + shift) - read(frame.point - shift) for shift in (combine_xyz(span), combine_xyz(0.0, span)))), math("DIVIDE", 0.5, span))


# --- [STATISTICS]


def statistic(image: Input, kind: Literal["Mean", "Standard Deviation", "Minimum", "Maximum"], /, *, channel: Component = "Red") -> Expr:
    """One number over every pixel of an image's channel."""
    return Expr(kind=bpy.types.CompositorNodeLevels, inputs=(("Image", image), ("Channel", channel)), socket=kind)


def percentile(image: Expr, share: Input[float], /) -> Expr:
    """Value that a share of an image's nonzero pixels stay below.

    Returns:
        Value within 1/4096 of the image's largest, found by halving the range that holds it twelve times.
    """
    occupied = statistic(image > 0.0, "Mean")

    def halved(_step: Expr, held: Bracket) -> Bracket:
        middle = (held.low + held.high) * 0.5
        reached = statistic((image > 0.0) * (image < middle), "Mean") / occupied > share
        return Bracket(low=switch(reached, middle, held.low), high=switch(reached, held.high, middle))

    return repeat_zone(12, Bracket(low=math("MULTIPLY", occupied, 0.0), high=statistic(image, "Maximum")), halved).high


# --- [GLARE]


def bloomed(image: Expr, width: Input[float]) -> Expr:
    """Averages an image over every octave of blur from one pixel to a width in pixels.

    Returns:
        The two nearest whole counts of octaves blended. The Glare node runs one whole count, so its bloom jumps in size as a width changes.
    """
    shortest = shorter(dimensions(image))
    octaves = math("LOGARITHM", math("MINIMUM", math("MAXIMUM", width, 2.0), shortest), 2.0)
    whole, most = math("FLOOR", octaves), math("FLOOR", math("LOGARITHM", shortest, 2.0))
    lower, upper, part = math("MINIMUM", whole, most), math("MINIMUM", whole + 1.0, most), octaves - whole

    def summed(count: Expr) -> Expr:
        return vector_math("SCALE", glare(image, "Bloom", inputs={"Size": 2.0 ** (count + 0.5) / shortest}), count)

    return vector_math("DIVIDE", mix(part, summed(lower), summed(upper)), mix(part, lower, upper))


def streaked(image: Expr, length: Input[float], angle: Input[float]) -> Expr:
    """Smears an image both ways along an angle, brightest at its source and gone at a length in pixels.

    Returns:
        Light fading over the length at any picture size. The Glare node's streaks reach a fixed number of pixels and shorten as a picture grows.
    """
    diagonal = vector_math("LENGTH", dimensions(image))

    def arm(share: float, turn: float) -> Expr:
        reach = math("MULTIPLY", length, share)
        settings = (("Translation Amount", reach / diagonal), ("Translation Direction", math("ADD", angle, turn)), ("Samples", math("CEIL", math("LOGARITHM", math("MAXIMUM", reach, 2.0), 2.0))))
        return Expr(kind=bpy.types.CompositorNodeDBlur, inputs=(("Image", image), *settings), socket="Image", socket_type=bpy.types.NodeSocketColor)

    first, *rest = (vector_math("SCALE", arm(share, turn), 1.0 / 6.0) for share in (1.0, 1.0 / 4.0, 1.0 / 16.0) for turn in (0.0, pi))
    return sum(rest, first)


# --- [CONVOLUTION]


def bokeh_blurred(image: Input, bokeh: Expr, radius: Input, /) -> Expr:
    """Blurs each pixel through a bokeh image at its own radius in pixels."""
    inputs = (("Image", image), ("Bokeh", bokeh), ("Size", radius))
    return Expr(kind=bpy.types.CompositorNodeBokehBlur, inputs=inputs, socket="Image", socket_type=bpy.types.NodeSocketColor)


def iris_convolved(image: Input, bokeh: Expr, radius: Input[float]) -> Expr:
    """Blurs a whole image evenly through a bokeh image at a radius in pixels, keeping its light.

    Returns:
        The image convolved with the bokeh sampled at the exact radius. The Bokeh Blur node rounds one radius for a whole image down to whole pixels.
    """
    reach = math("MAXIMUM", radius, 0.5)
    side = math("MULTIPLY_ADD", math("CEIL", reach), 2.0, 1.0)
    canvas = Expr(kind=bpy.types.CompositorNodeBlankImage, inputs=(("Size", combine_xyz(side, side)),), socket="Image", socket_type=bpy.types.NodeSocketColor)
    pixel = Expr(kind=bpy.types.CompositorNodeImageCoordinates, inputs=(("Image", canvas),), socket="Pixel", socket_type=bpy.types.NodeSocketVector)
    centered = vector_math("SUBTRACT", pixel, vector_math("MULTIPLY", combine_xyz(side - 1.0, side - 1.0), (0.5, 0.5, 0.0)))
    uv = vector_math("ADD", vector_math("SCALE", centered, 0.5 / reach), (0.5, 0.5, 1.0))
    return convolve_psf(image, uv_mapped(bokeh, uv, interpolation="Anisotropic"), normalize=True)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Highlights", "antialiased", "bloomed", "bokeh_blurred", "gradient", "iris_convolved", "neighbor", "percentile", "statistic", "streaked"]
