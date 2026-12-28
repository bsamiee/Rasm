"""Compositor neighborhood statistics, sampling, point-spread functions, and glare."""

from collections.abc import Callable, Iterator, Mapping
from functools import reduce
from itertools import starmap
from math import pi
from types import MappingProxyType
from typing import Annotated, Literal

import bpy
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.compositing.operations.coordinates import dimensions, FrameSpace, PixelGrid, shorter, uv_mapped
from rasm.image_data.generated import GeneratedImage
from rasm.nodes.expressions.conditions import switch, where
from rasm.nodes.expressions.values import combine_color, combine_xyz, Component, Expr, Input, math, mix, positive, set_alpha, socket_type_of, vector_math
from rasm.nodes.expressions.zones import repeat_zone
from rasm.nodes.interfaces.sockets import NodeInput
from rasm.nodes.settings.images import image_texture
from rasm.records.fields import NonNegative

# --- [TYPES] ----------------------------------------------------------------------------


class Highlights(msgspec.Struct, frozen=True, kw_only=True):
    """Bright parts an effect starts from."""

    threshold: Annotated[Input[NonNegative], NodeInput(node=bpy.types.CompositorNodeGlare, input="Highlights Threshold")] = 1.0
    smoothness: Annotated[Input[NonNegative], NodeInput(node=bpy.types.CompositorNodeGlare, input="Highlights Smoothness")] = 0.1

    def isolated(self, image: Expr, /) -> Expr:
        """Light of an image above the threshold, unclamped, inside a graph."""
        return glare(image, threshold=self.threshold, smoothness=self.smoothness, output="Highlights")


class Bracket(msgspec.Struct, frozen=True):
    """Range a percentile lies in."""

    low: Expr
    high: Expr


class Lifting(msgspec.Struct, frozen=True, kw_only=True):
    """Sums over runs of pixels that double each pass, and the part of a bin still to add."""

    block: Annotated[Expr, bpy.types.NodeSocketColor]
    total: Expr
    cursor: Expr
    remaining: Expr
    step: Expr


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [GLARE]


def glare(
    image: Input,
    kind: Input = "Fog Glow",
    /,
    *,
    quality: Input = "High",
    threshold: Input = 0.0,
    smoothness: Input = 0.0,
    inputs: Mapping[str | int, Input] | Mapping[str, Input] = MappingProxyType({}),
    output: Literal["Image", "Glare", "Highlights"] = "Glare",
) -> Expr:
    """Builds glare from the selected optical effect, highlights, and kernel inputs."""
    merged: dict[str | int, Input] = {"Image": image, "Type": kind, "Quality": quality, "Highlights Threshold": threshold, "Highlights Smoothness": smoothness, **inputs}
    return Expr(kind=bpy.types.CompositorNodeGlare, inputs=tuple(merged.items()), socket=output, socket_type=bpy.types.NodeSocketColor)


def add_light(picture: Expr, light: Expr, /, *, color: Input | None = None, strength: Input[float] = 1.0) -> Expr:
    """Adds light to a picture, multiplied by a color and a strength."""
    return mix(1.0, picture, vector_math("SCALE", light if color is None else vector_math("MULTIPLY", light, color), strength), blend="ADD")


def scattered(image: Expr, spread: Callable[[Expr], Expr], /) -> Expr:
    """Spreads the light of a picture and what it covers alike, so that a figure cut out is as bright over any background as it would be within the picture.

    Returns:
        The spread picture. One without a hole is spread once, as its coverage stays whole.
    """
    alpha = image["Alpha"]
    return set_alpha(spread(image), switch(statistic(alpha, "Minimum") < 1.0, 1.0, vector_math("DOT_PRODUCT", spread(alpha), (1.0 / 3.0,) * 3)))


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


# --- [SMOOTHING]


def bilateral(value: Expr, guide: Expr, coverage: Expr, frame: FrameSpace, fallback: Input[float], *, bounds: tuple[float, float], pairs: int, radius: float) -> Expr:
    """Smooths a value within guide slices through a coverage-weighted bilateral grid, cells holding no coverage reading the fallback."""
    low, high = bounds
    position = math("MULTIPLY_ADD", guide, 1.0 / (high - low), low / (low - high), clamp=True)
    weights = tuple(math("SUBTRACT", 1.0, abs(math("MULTIPLY_ADD", position, float(2 * pairs - 1), float(-index))), clamp=True) for index in range(2 * pairs))
    weighted = coverage * value
    sides: tuple[tuple[Component, Component], ...] = (("Red", "Green"), ("Blue", "Alpha"))

    size = frame.pixel_size((radius, radius, 0.0))

    def blurred_pair(lower: int, upper: int) -> Expr:
        return blurred(combine_color(*(moment * weights[index] for index in (lower, upper) for moment in (weighted, coverage))), size)

    cells = tuple(
        (weights[index], grid[moment], grid[mass]) for lower in range(0, 2 * pairs, 2) for grid in (blurred_pair(lower, lower + 1),) for index, (moment, mass) in zip((lower, lower + 1), sides)
    )
    first, *rest = cells
    numerator, denominator = (reduce(lambda total, cell: math("MULTIPLY_ADD", cell[0], cell[side], total), rest, math("MULTIPLY", first[0], first[side])) for side in (1, 2))
    return where(denominator > 0.0, numerator / denominator, fallback)


def blurred(
    image: Input, size: Input, *, kind: Input = "Gaussian", extend_bounds: Input | None = None, separable: Input | None = None, socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketColor
) -> Expr:
    """Blur over a pixel size per axis using the native kernel and bounds controls."""
    controls = (("Extend Bounds", extend_bounds), ("Separable", separable))
    inputs = (("Image", image), ("Size", size), ("Type", kind), *((key, value) for key, value in controls if value is not None))
    return Expr(kind=bpy.types.CompositorNodeBlur, inputs=inputs, socket="Image", socket_type=socket_type)


def filtered(image: Input, kind: Input, *, factor: Input = 1.0) -> Expr:
    """Apply a native filter kernel at the supplied factor."""
    return Expr(kind=bpy.types.CompositorNodeFilter, inputs=(("Image", image), ("Fac", factor), ("Type", kind)), socket="Image", socket_type=bpy.types.NodeSocketColor)


def denoised(image: Input, /, *, albedo: Input | None = None, normal: Input | None = None, hdr: Input | None = None, prefilter: Input | None = None, quality: Input | None = None) -> Expr:
    """Applies native spatial denoising with optional guides and the host's defaults for omitted controls."""
    controls = (("Albedo", albedo), ("Normal", normal if albedo is not None else None), ("HDR", hdr), ("Prefilter", prefilter), ("Quality", quality))
    return Expr(
        kind=bpy.types.CompositorNodeDenoise, inputs=(("Image", image), *((socket, value) for socket, value in controls if value is not None)), socket="Image", socket_type=bpy.types.NodeSocketColor
    )


def antialiased(image: Expr, /) -> Expr:
    """Smooths the stairs of hard edges in a mask or a picture."""
    return Expr(kind=bpy.types.CompositorNodeAntiAliasing, inputs=(("Image", image),), socket="Image", socket_type=socket_type_of(image))


def height_slope(height: Expr, frame: FrameSpace, span: Input[float], /) -> Expr:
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


# --- [CONVOLUTION]


def convolved(image: Input, kernel: GeneratedImage | Expr, /, *, color: bool = True, normalize: bool = False) -> Expr:
    """Convolves an image with a kernel, generated or computed in the graph.

    Args:
        image: Image to spread.
        kernel: Weight of each pixel around the center.
        color: Whether each channel has a kernel of its own.
        normalize: Whether the kernel is scaled to sum to one, which keeps the light of the image.

    Returns:
        Weighted sum around each pixel.
    """
    held = image_texture(kernel) if isinstance(kernel, GeneratedImage) else kernel
    kind, socket = ("Color", "Color Kernel") if color else ("Float", "Float Kernel")
    inputs = (("Image", image), ("Kernel Data Type", kind), (socket, held), ("Normalize Kernel", normalize))
    return Expr(kind=bpy.types.CompositorNodeConvolve, inputs=inputs, socket="Image", socket_type=bpy.types.NodeSocketColor)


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
    return convolved(image, uv_mapped(bokeh, uv, interpolation="Anisotropic"), normalize=True)


# --- [SAMPLING]


def ranked(source: Expr, offsets: tuple[tuple[float, float], ...], rank: int) -> tuple[Expr, Expr]:
    """Orders a single-channel source over pixel offsets through a Batcher merge network, taps outside the data window ordered first."""
    grid = PixelGrid.of(source)
    count = len(offsets)
    stages = (
        ((i + j, i + j + k) for j in range(k % p, count - k, 2 * k) for i in range(min(k, count - j - k)) if (i + j) // (2 * p) == (i + j + k) // (2 * p))
        for p in (1 << exponent for exponent in range((count - 1).bit_length()))
        for k in (p >> shift for shift in range(p.bit_length()))
    )

    def tap(dx: float, dy: float) -> tuple[Expr, Expr]:
        uv = grid.at((dx, dy, 0.0), grid.inverse)
        return uv_mapped(source, uv, interpolation="Nearest", socket_type=bpy.types.NodeSocketFloat), (uv["X"] > 0.0) * (uv["X"] < 1.0) * ((uv["Y"] > 0.0) * (uv["Y"] < 1.0))

    def compared(low: int, high: int, left: tuple[Expr, Expr], right: tuple[Expr, Expr]) -> tuple[tuple[int, tuple[Expr, Expr]], tuple[int, tuple[Expr, Expr]]]:
        value, valid = left
        peer, peer_valid = right
        choose = (valid > peer_valid) + math("COMPARE", valid, peer_valid, 0.0) * (value > peer)
        return (low, (where(choose, peer, value), math("MINIMUM", valid, peer_valid))), (high, (where(choose, value, peer), math("MAXIMUM", valid, peer_valid)))

    def staged(wires: tuple[tuple[Expr, Expr], ...], pairs: Iterator[tuple[int, int]]) -> tuple[tuple[Expr, Expr], ...]:
        updates = dict(row for low, high in pairs for row in compared(low, high, wires[low], wires[high]))
        return tuple(starmap(updates.get, enumerate(wires)))

    taps = tuple(starmap(tap, offsets))
    return reduce(staged, stages, taps)[count - rank][0], sum((valid for _, valid in taps[1:]), taps[0][1])


def tiled(tile: Expr, position: Expr, density: Input[float], correlation: NDArray[numpy.float64]) -> Expr:
    """Samples a wrapped tile of standard normal scores, each channel divided by the deviation bilinear interpolation leaves at its sub-texel phase."""
    step = 1.0 / 256.0
    sides = dimensions(tile)
    scale = combine_xyz(sides["X"], sides["Y"], 1.0)
    texel = vector_math("SNAP", vector_math("MULTIPLY_ADD", vector_math("SCALE", position, density), (1.0, 1.0, 0.0), (0.5 * step, 0.5 * step, 0.0)), (step, step, step))
    sample = uv_mapped(tile, vector_math("ADD", texel / scale, (0.0, 0.0, 1.0)), extension=("Repeat", "Repeat"))
    phase = vector_math("FRACTION", texel - (0.5, 0.5, 0.5))
    spread = phase * ((1.0, 1.0, 1.0) - phase)
    across, up = spread["X"], spread["Y"]

    def restored(channel: Component, width: float, height: float, diagonal: float, antidiagonal: float) -> Expr:
        variance = math(
            "MULTIPLY_ADD",
            up,
            math("MULTIPLY_ADD", across, 4.0 - 4.0 * width - 4.0 * height + 2.0 * (diagonal + antidiagonal), -2.0 * (1.0 - height)),
            math("MULTIPLY_ADD", across, -2.0 * (1.0 - width), 1.0),
        )
        return sample[channel] / math("SQRT", variance)

    red, green, blue, alpha = map(restored, ("Red", "Green", "Blue", "Alpha"), *map(tuple, numpy.asarray(correlation, dtype=numpy.float64).tolist()))
    return combine_color(red, green, blue, alpha)


def block_mean(frame: FrameSpace, source: Expr, length: Input[float]) -> Expr:
    """Averages occupied displayed-square bins via two separable 1D binary-lifting pyramid Repeat Zones (0 `CompositorNodeConvolve` passes, exact float32 HDR arithmetic on CPU and GPU)."""
    channels: tuple[Component, Component, Component, Component] = ("Red", "Green", "Blue", "Alpha")
    sides = dimensions(source)
    span = switch(math("GREATER_THAN", length, 0.0), (1.0, 1.0, 0.0), frame.pixel_size(length))
    origin = vector_math("MULTIPLY", sides, frame.margin)
    grid = PixelGrid.of(source)
    center = vector_math("DIVIDE", grid.base, grid.inverse)
    pixel = vector_math("FLOOR", center)
    cell = vector_math("FLOOR", vector_math("DIVIDE", vector_math("SUBTRACT", center, origin), span))
    lower = vector_math("MAXIMUM", vector_math("CEIL", vector_math("MULTIPLY_ADD", cell, span, origin) - (0.5, 0.5, 0.0)), (0.0, 0.0, 0.0))
    upper = vector_math("MINIMUM", vector_math("CEIL", vector_math("MULTIPLY_ADD", vector_math("ADD", cell, (1.0, 1.0, 0.0)), span, origin) - (0.5, 0.5, 0.0)), sides)
    count = vector_math("MAXIMUM", upper - lower, (1.0, 1.0, 0.0))

    def pass_1d(image: Expr, axis: Literal["X", "Y"]) -> Expr:
        max_count = math("MAXIMUM", math("MINIMUM", math("CEIL", span[axis]), sides[axis]), 1.0)
        levels = Expr.of(bpy.types.FunctionNodeFloatToInt, math("LOGARITHM", max_count + 1.5, 2.0), rounding_mode="FLOOR")
        iterations = Expr.of(bpy.types.FunctionNodeIntegerMath, levels, 1, operation="ADD")

        def lifted(_iteration: Expr, held: Lifting) -> Lifting:
            left = math("FLOOR", held.remaining * 0.5)
            take = (held.remaining - left * 2.0) > 0.5

            def sampled_at(along: Expr) -> Expr:
                x, y = (((along if coordinate == axis else pixel[coordinate]) + 0.5) / sides[coordinate] for coordinate in ("X", "Y"))
                return uv_mapped(held.block, combine_xyz(x, y, 1.0), interpolation="Nearest")

            reached, neighbor = sampled_at(held.cursor), sampled_at(pixel[axis] + held.step)
            return Lifting(
                block=combine_color(*(held.block[channel] + neighbor[channel] for channel in channels)),
                total=where(take, combine_color(*(held.total[channel] + reached[channel] for channel in channels)), held.total),
                cursor=held.cursor + take * held.step,
                remaining=left,
                step=held.step * 2.0,
            )

        start = Lifting(block=image, total=combine_color(0.0, 0.0, 0.0, 0.0), cursor=lower[axis], remaining=count[axis], step=positive(1.0))
        finished = repeat_zone(iterations, start, lifted)
        reciprocal = math("DIVIDE", 1.0, count[axis])
        return combine_color(*(finished.total[channel] * reciprocal for channel in channels))

    averaged = pass_1d(pass_1d(source, "X"), "Y")
    return switch(math("GREATER_THAN", length, 0.0), source, averaged)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "Highlights",
    "add_light",
    "antialiased",
    "bilateral",
    "block_mean",
    "bloomed",
    "blurred",
    "bokeh_blurred",
    "convolved",
    "denoised",
    "filtered",
    "height_slope",
    "iris_convolved",
    "percentile",
    "ranked",
    "scattered",
    "statistic",
    "streaked",
    "tiled",
]
