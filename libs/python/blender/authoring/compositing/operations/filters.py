"""Compositor neighborhood statistics, sampling, point-spread functions, and glare."""

from collections.abc import Iterator, Mapping
from functools import reduce
from itertools import starmap
from types import MappingProxyType
from typing import Final, Literal

import bpy
from expression import Some
import numpy
from numpy.typing import NDArray

from rasm.compositing.operations.coordinates import dimensions, FrameSpace, PixelGrid, uv_mapped
from rasm.nodes.controls.images import Generated
from rasm.nodes.expressions.choices import switched, where
from rasm.nodes.expressions.regions import repeat_zone
from rasm.nodes.expressions.terms import Component, Expr, float_to_int, integer_math, math, rgba, Scalar, Term, vector, xyz
from rasm.nodes.interfaces.declarations import Interface
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.stock import StockInput

# --- [TYPES] ----------------------------------------------------------------------------

type GlareType = Literal["Bloom", "Ghosts", "Streaks", "Fog Glow", "Simple Star", "Sun Beams", "Kernel"]

type GlareQuality = Literal["High", "Medium", "Low"]


# --- [OPERATIONS] -----------------------------------------------------------------------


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
    """Builds glare from the selected optical effect, highlights, and kernel inputs."""
    merged: dict[str, Term] = {"Image": image, "Type": kind, "Quality": quality, "Highlights Threshold": threshold, "Highlights Smoothness": smoothness, **inputs}
    return Expr(kind=bpy.types.CompositorNodeGlare, inputs=tuple(merged.items()), socket=output, socket_type=bpy.types.NodeSocketColor)


HIGHLIGHTS: Final = Interface(
    inputs=(
        Socket(key="threshold", kind=StockInput(node=bpy.types.CompositorNodeGlare, input="Highlights Threshold")),
        Socket(key="smoothness", kind=StockInput(node=bpy.types.CompositorNodeGlare, input="Highlights Smoothness")),
    )
)


def highlight(source: Scalar, threshold: Scalar, smoothness: Scalar) -> Expr:
    """Unclamped scene-linear highlights of a source at full quality, read at the Glare node's `Highlights`."""
    return Expr(
        kind=bpy.types.CompositorNodeGlare,
        inputs=(("Image", source), ("Highlights Threshold", threshold), ("Highlights Smoothness", smoothness), ("Quality", "High")),
        socket="Highlights",
        socket_type=bpy.types.NodeSocketColor,
    )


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


def bilateral(value: Expr, guide: Expr, coverage: Expr, frame: FrameSpace, fallback: Scalar, *, bounds: tuple[float, float], pairs: int, radius: float) -> Expr:
    """Smooths a value within guide slices through a coverage-weighted bilateral grid, cells holding no coverage reading the fallback."""
    low, high = bounds
    position = math("MULTIPLY_ADD", guide, 1.0 / (high - low), low / (low - high), clamp=True)
    weights = tuple(math("SUBTRACT", 1.0, abs(math("MULTIPLY_ADD", position, float(2 * pairs - 1), float(-index))), clamp=True) for index in range(2 * pairs))
    weighted = coverage * value
    sides: tuple[tuple[Component, Component], ...] = (("Red", "Green"), ("Blue", "Alpha"))

    size = frame.pixel_size((radius, radius, 0.0))

    def blurred_pair(lower: int, upper: int) -> Expr:
        return blurred(rgba(*(moment * weights[index] for index in (lower, upper) for moment in (weighted, coverage))), size)

    cells = tuple(
        (weights[index], grid[moment], grid[mass]) for lower in range(0, 2 * pairs, 2) for grid in (blurred_pair(lower, lower + 1),) for index, (moment, mass) in zip((lower, lower + 1), sides)
    )
    first, *rest = cells
    numerator, denominator = (reduce(lambda total, cell: math("MULTIPLY_ADD", cell[0], cell[side], total), rest, math("MULTIPLY", first[0], first[side])) for side in (1, 2))
    return where(denominator > 0.0, numerator / denominator, fallback)


def tiled(tile: Expr, position: Expr, density: Scalar, correlation: NDArray[numpy.float64]) -> Expr:
    """Samples a wrapped tile of standard normal scores, each channel divided by the deviation bilinear interpolation leaves at its sub-texel phase."""
    step = 1.0 / 256.0
    sides = dimensions(tile)
    scale = xyz(sides["X"], sides["Y"], 1.0)
    texel = vector("SNAP", vector("MULTIPLY_ADD", vector("SCALE", position, density), (1.0, 1.0, 0.0), (0.5 * step, 0.5 * step, 0.0)), (step, step, step))
    sample = uv_mapped(tile, vector("ADD", texel / scale, (0.0, 0.0, 1.0)), extension=("Repeat", "Repeat"))
    phase = vector("FRACTION", texel - (0.5, 0.5, 0.5))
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
    return rgba(red, green, blue, alpha)


def blurred(image: Term, size: Term, *, socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketColor) -> Expr:
    """Blurs an image through the exact Gaussian over a pixel size per axis, its result read in `socket_type`."""
    return Expr(kind=bpy.types.CompositorNodeBlur, inputs=(("Image", image), ("Size", size), ("Type", "Gaussian")), socket="Image", socket_type=socket_type)


def filtered(image: Term, kind: str) -> Expr:
    """Filters an image through the Filter node's kernel of `kind`, a `Type` menu item (`Laplace`, `Sobel`, `Soften`)."""
    return Expr(kind=bpy.types.CompositorNodeFilter, inputs=(("Image", image), ("Type", kind)), socket="Image", socket_type=bpy.types.NodeSocketColor)


def denoised(image: Term, /, *, albedo: Term | None = None, normal: Term | None = None, hdr: Term | None = None, prefilter: Term | None = None, quality: Term | None = None) -> Expr:
    """Applies native spatial denoising with optional guides and the host's defaults for omitted controls."""
    controls = (("Albedo", albedo), ("Normal", normal if albedo is not None else None), ("HDR", hdr), ("Prefilter", prefilter), ("Quality", quality))
    return Expr(
        kind=bpy.types.CompositorNodeDenoise, inputs=(("Image", image), *((socket, value) for socket, value in controls if value is not None)), socket="Image", socket_type=bpy.types.NodeSocketColor
    )


def convolve_psf(image: Term, kernel_image: Term, /, *, color: bool = True, normalize: bool = False) -> Expr:
    """Convolves `image` with a point-spread function image on Blender's `CompositorNodeConvolve`."""
    kernel_type, kernel_socket = ("Color", "Color Kernel") if color else ("Float", "Float Kernel")
    return Expr(
        kind=bpy.types.CompositorNodeConvolve,
        inputs=(("Image", image), ("Kernel Data Type", kernel_type), (kernel_socket, kernel_image), ("Normalize Kernel", normalize)),
        socket="Image",
        socket_type=bpy.types.NodeSocketColor,
    )


def convolved(source: Term, kernel: Generated) -> Expr:
    """Convolves a source by a generated color kernel, unnormalized."""
    image = Expr(kind=bpy.types.CompositorNodeImage, content=Some(kernel), socket="Image", socket_type=bpy.types.NodeSocketColor).keyed(kernel.ownership.key)
    return convolve_psf(source, image)


def block_mean(frame: FrameSpace, source: Scalar, length: Scalar) -> Expr:
    """Averages occupied displayed-square bins via two separable 1D binary-lifting pyramid Repeat Zones (0 `CompositorNodeConvolve` passes, exact float32 HDR arithmetic on CPU and GPU)."""
    channels: tuple[Component, Component, Component, Component] = ("Red", "Green", "Blue", "Alpha")
    sides = dimensions(source)
    span = switched(math("GREATER_THAN", length, 0.0), (1.0, 1.0, 0.0), frame.pixel_size(length))
    origin = vector("MULTIPLY", sides, frame.margin)
    grid = PixelGrid.of(source)
    center = vector("DIVIDE", grid.base, grid.inverse)
    pixel = vector("FLOOR", center)
    cell = vector("FLOOR", vector("DIVIDE", vector("SUBTRACT", center, origin), span))
    lower = vector("MAXIMUM", vector("CEIL", vector("MULTIPLY_ADD", cell, span, origin) - (0.5, 0.5, 0.0)), (0.0, 0.0, 0.0))
    upper = vector("MINIMUM", vector("CEIL", vector("MULTIPLY_ADD", vector("ADD", cell, (1.0, 1.0, 0.0)), span, origin) - (0.5, 0.5, 0.0)), sides)
    count = vector("MAXIMUM", upper - lower, (1.0, 1.0, 0.0))

    def pass_1d(image: Term, axis: Literal["X", "Y"]) -> Expr:
        max_count = math("MAXIMUM", math("MINIMUM", math("CEIL", span[axis]), sides[axis]), 1.0)
        iterations = integer_math("ADD", float_to_int(math("LOGARITHM", max_count + 1.5, 2.0), rounding_mode="FLOOR"), 1)

        def step_body(_iteration: Expr, state: Mapping[str, Expr]) -> Mapping[str, Term]:
            block, accum, cursor, remaining, step = state["Block"], state["Accum"], state["Cursor"], state["Remaining"], state["Step"]
            next_remaining = math("FLOOR", remaining * 0.5)
            take = (remaining - next_remaining * 2.0) > 0.5

            def sampled_at(along: Expr) -> Expr:
                x, y = (((along if coordinate == axis else pixel[coordinate]) + 0.5) / sides[coordinate] for coordinate in ("X", "Y"))
                return uv_mapped(block, xyz(x, y, 1.0), interpolation="Nearest")

            sampled_block, neighbor_block = sampled_at(cursor), sampled_at(pixel[axis] + step)
            return {
                "Block": rgba(*(block[channel] + neighbor_block[channel] for channel in channels)),
                "Accum": where(take, rgba(*(accum[channel] + sampled_block[channel] for channel in channels)), accum),
                "Cursor": cursor + take * step,
                "Remaining": next_remaining,
                "Step": step * 2.0,
            }

        finished = repeat_zone(
            iterations,
            (
                ("Block", bpy.types.NodeSocketColor, image),
                ("Accum", bpy.types.NodeSocketColor, (0.0, 0.0, 0.0, 0.0)),
                ("Cursor", bpy.types.NodeSocketFloat, lower[axis]),
                ("Remaining", bpy.types.NodeSocketFloat, count[axis]),
                ("Step", bpy.types.NodeSocketFloat, 1.0),
            ),
            step_body,
        )
        reciprocal = math("DIVIDE", 1.0, count[axis])
        return rgba(*(finished["Accum"][channel] * reciprocal for channel in channels))

    averaged = pass_1d(pass_1d(source, "X"), "Y")
    return switched(math("GREATER_THAN", length, 0.0), source, averaged)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["HIGHLIGHTS", "bilateral", "block_mean", "blurred", "convolve_psf", "convolved", "denoised", "filtered", "glare", "highlight", "ranked", "tiled"]
