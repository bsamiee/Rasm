"""Compositor neighborhood statistics, sampling, point-spread functions, and glare."""

from collections.abc import Iterator, Mapping
from functools import reduce
from itertools import starmap
from types import MappingProxyType
from typing import Annotated, Final, Literal

import bpy
import msgspec
import numpy
from numpy.typing import NDArray
from rasm.nodes.expressions.conditions import switch, where
from rasm.nodes.expressions.values import combine_color, combine_xyz, Component, Expr, float_to_integer, Input, integer_math, math, positive, vector_math
from rasm.nodes.expressions.zones import repeat_zone
from rasm.nodes.interfaces.panels import Interface
from rasm.nodes.settings.images import image_texture

from rasm.compositing.operations.coordinates import dimensions, FrameSpace, PixelGrid, uv_mapped
from rasm.image_data.generated import GeneratedImage
from rasm.nodes.interfaces.sockets import NodeInput, Socket

# --- [VALUES] ---------------------------------------------------------------------------

HIGHLIGHTS: Final = Interface(
    inputs=(
        Socket(key="threshold", kind=NodeInput(node=bpy.types.CompositorNodeGlare, input="Highlights Threshold")),
        Socket(key="smoothness", kind=NodeInput(node=bpy.types.CompositorNodeGlare, input="Highlights Smoothness")),
    )
)

# --- [TYPES] ----------------------------------------------------------------------------


class Lifting(msgspec.Struct, frozen=True, kw_only=True):
    """Sums over runs of pixels that double each pass, and the part of a bin still to add."""

    block: Annotated[Expr, bpy.types.NodeSocketColor]
    total: Expr
    cursor: Expr
    remaining: Expr
    step: Expr


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [HIGHLIGHTS]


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


def highlight(source: Input[float], threshold: Input[float], smoothness: Input[float]) -> Expr:
    """Read unclamped highlights at full quality."""
    return glare(source, threshold=threshold, smoothness=smoothness, output="Highlights")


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


# --- [CONVOLUTION]


def convolve_psf(image: Input, kernel_image: Input, /, *, color: bool = True, normalize: bool = False) -> Expr:
    """Convolves `image` with a point-spread function image on Blender's `CompositorNodeConvolve`."""
    kernel_type, kernel_socket = ("Color", "Color Kernel") if color else ("Float", "Float Kernel")
    return Expr(
        kind=bpy.types.CompositorNodeConvolve,
        inputs=(("Image", image), ("Kernel Data Type", kernel_type), (kernel_socket, kernel_image), ("Normalize Kernel", normalize)),
        socket="Image",
        socket_type=bpy.types.NodeSocketColor,
    )


def convolved(source: Input, kernel: GeneratedImage) -> Expr:
    """Convolves a source by a generated color kernel, unnormalized."""
    image = image_texture(kernel).keyed(kernel.ownership.key)
    return convolve_psf(source, image)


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
        iterations = integer_math("ADD", float_to_integer(math("LOGARITHM", max_count + 1.5, 2.0), rounding_mode="FLOOR"), 1)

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

__all__ = ["HIGHLIGHTS", "bilateral", "block_mean", "blurred", "convolve_psf", "convolved", "denoised", "filtered", "glare", "highlight", "ranked", "tiled"]
