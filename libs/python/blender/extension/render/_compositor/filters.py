"""Filter primitives a compositor graph composes: rank statistics over tap sets, bilateral grids, unit-variance tile sampling, Gaussian blur, kernel convolution, and block means."""

from collections.abc import Iterator
from functools import reduce
from itertools import product, starmap

import bpy
from expression import Some
import numpy
from numpy.typing import NDArray

from ...nodes._content import Generated
from ...nodes._graphs import Component, Expr, math, rgba, Scalar, switched, Term, vector, where, xyz
from .coordinates import dimensions, FrameSpace, PixelGrid, uv_mapped

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [STATISTICS]


def ranked(source: Expr, offsets: tuple[tuple[float, float], ...], rank: int) -> tuple[Expr, Expr]:
    """Orders a single-channel source over pixel offsets through a Batcher merge network, taps outside the data window ordered first.

    Args:
        source: Single-channel image sampled at each offset.
        offsets: Pixel offsets of the taps.
        rank: Position from the brightest of the value read.

    Returns:
        `rank`-th brightest tap value and count of taps inside the data window.
    """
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
    """Smooths a value within guide slices through a coverage-weighted bilateral grid, cells holding no coverage reading the fallback.

    Args:
        value: Value the grid averages.
        guide: Guide whose range splits the grid into slices.
        coverage: Weight of each pixel, its alpha for associated images.
        frame: Displayed frame the blur radius measures against.
        fallback: Value where the guide's slices hold no coverage.
        bounds: Guide range the slices span, values past it clamped to the end slices.
        pairs: Count of slice pairs, each pair packed into one blurred image.
        radius: Blur radius over the greater frame side.

    Returns:
        Grid average at each pixel's guide.
    """
    low, high = bounds
    position = math("MULTIPLY_ADD", guide, 1.0 / (high - low), low / (low - high), clamp=True)
    weights = tuple(math("SUBTRACT", 1.0, abs(math("MULTIPLY_ADD", position, float(2 * pairs - 1), float(-index))), clamp=True) for index in range(2 * pairs))
    weighted = coverage * value
    sides: tuple[tuple[Component, Component], ...] = (("Red", "Green"), ("Blue", "Alpha"))

    def blurred(lower: int, upper: int) -> Expr:
        red, green, blue, alpha = weighted * weights[lower], coverage * weights[lower], weighted * weights[upper], coverage * weights[upper]
        return Expr(
            kind=bpy.types.CompositorNodeBlur,
            inputs=(("Image", rgba(red, green, blue, alpha)), ("Size", frame.pixel_size((radius, radius, 0.0)))),
            socket="Image",
            socket_type=bpy.types.NodeSocketColor,
        )

    cells = tuple((weights[index], grid[moment], grid[mass]) for lower in range(0, 2 * pairs, 2) for grid in (blurred(lower, lower + 1),) for index, (moment, mass) in zip((lower, lower + 1), sides))
    first, *rest = cells
    numerator, denominator = (reduce(lambda total, cell: math("MULTIPLY_ADD", cell[0], cell[side], total), rest, math("MULTIPLY", first[0], first[side])) for side in (1, 2))
    return where(denominator > 0.0, numerator / denominator, fallback)


# --- [SAMPLING]


def tiled(tile: Expr, position: Expr, density: Scalar, correlation: NDArray[numpy.float64]) -> Expr:
    """Samples a wrapped tile of standard normal scores, each channel divided by the deviation bilinear interpolation leaves at its sub-texel phase.

    Args:
        tile: Tile image of four channels.
        position: Sampled positions in any planar unit.
        density: Tile texels per position unit.
        correlation: Per-channel neighbor products of the tile from `imaging.correlated`.

    Returns:
        Unit-variance samples of every channel.
    """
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


# --- [CONVOLUTION]


def blurred(image: Term, size: Term, *, socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketColor) -> Expr:
    """Blurs an image through the exact Gaussian over a pixel size per axis, where the Blur node's default Fast Gaussian approximates it, its result read in `socket_type`."""
    return Expr(kind=bpy.types.CompositorNodeBlur, inputs=(("Image", image), ("Size", size), ("Type", "Gaussian")), socket="Image", socket_type=socket_type)


def filtered(image: Term, kind: str) -> Expr:
    """Filters an image through the Filter node's kernel of `kind`, a `Type` menu item (`Laplace`, `Sobel`, `Soften`)."""
    return Expr(kind=bpy.types.CompositorNodeFilter, inputs=(("Image", image), ("Type", kind)), socket="Image", socket_type=bpy.types.NodeSocketColor)


def convolved(source: Term, kernel: Generated) -> Expr:
    """Convolves a source by a generated color kernel, unnormalized."""
    image = Expr(kind=bpy.types.CompositorNodeImage, content=Some(kernel), socket="Image", socket_type=bpy.types.NodeSocketColor).keyed(kernel.ownership.key)
    return Expr(
        kind=bpy.types.CompositorNodeConvolve,
        inputs=(("Image", source), ("Kernel Data Type", "Color"), ("Color Kernel", image), ("Normalize Kernel", False)),
        socket="Image",
        socket_type=bpy.types.NodeSocketColor,
    )


def block_mean(frame: FrameSpace, source: Scalar, length: Scalar) -> Expr:
    """Averages occupied displayed-square bins through rectangular convolution.

    Args:
        frame: Displayed camera placement within the source data window.
        source: Image averaged.
        length: Bin side in displayed units, single pixels at 0.

    Returns:
        Bin mean of each pixel's bin.
    """
    sides = dimensions(source)
    span = switched(math("GREATER_THAN", length, 0.0), (1.0, 1.0, 0.0), frame.pixel_size(length))
    origin = vector("MULTIPLY", sides, frame.margin)
    grid = PixelGrid.of(source)

    def bounded(center: Scalar | tuple[float, ...]) -> tuple[Expr, Expr]:
        cell = vector("FLOOR", vector("DIVIDE", vector("SUBTRACT", center, origin), span))
        lower = vector("MAXIMUM", vector("CEIL", vector("MULTIPLY_ADD", cell, span, origin) - (0.5, 0.5, 0.0)), (0.0, 0.0, 0.0))
        upper = vector("MINIMUM", vector("CEIL", vector("MULTIPLY_ADD", vector("ADD", cell, (1.0, 1.0, 0.0)), span, origin) - (0.5, 0.5, 0.0)), sides)
        return lower, upper - lower

    candidates = (vector("MAXIMUM", vector("FLOOR", span), (1.0, 1.0, 0.0)), vector("CEIL", span), bounded((0.5, 0.5, 0.0))[1], bounded(sides - (0.5, 0.5, 0.0))[1])
    lower, count = bounded(vector("DIVIDE", grid.base, grid.inverse))
    uv = vector("ADD", vector("DIVIDE", vector("ADD", lower + vector("FLOOR", vector("SCALE", count, 0.5)), (0.5, 0.5, 0.0)), sides), (0.0, 0.0, 1.0))

    def averaged(x: int, y: int) -> tuple[Expr, Expr]:
        horizontal, vertical = candidates[x]["X"], candidates[y]["Y"]
        kernel = Expr(kind=bpy.types.CompositorNodeBlankImage, inputs=(("Color", (1.0,) * 4), ("Size", xyz(horizontal, vertical))), socket="Image", socket_type=bpy.types.NodeSocketColor)
        image = Expr(kind=bpy.types.CompositorNodeConvolve, inputs=(("Image", source), ("Float Kernel", kernel)), socket="Image", socket_type=bpy.types.NodeSocketColor)
        return uv_mapped(image, uv, interpolation="Nearest", extension=("Extend", "Extend")), math("COMPARE", count["X"], horizontal, 0.0) * math("COMPARE", count["Y"], vertical, 0.0)

    (first, _), *rest = starmap(averaged, product(range(len(candidates)), repeat=2))
    return reduce(lambda held, step: where(step[1], step[0], held), rest, first)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["bilateral", "block_mean", "blurred", "convolved", "filtered", "ranked", "tiled"]
