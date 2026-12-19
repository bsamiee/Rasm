"""Compositor look-up tables for sampled OCIO transforms."""

from collections.abc import Mapping
from typing import Annotated, Final

import bpy
from expression import Ok, Some
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.imaging.color.luts import cube_split, Lattice, Logarithmic, Rational, Uniform
from rasm.imaging.color.processors import converted, processor
from rasm.imaging.files.buffers import applied
from rasm.records.faults import Outcome
from rasm.records.stores import content_hash

from ...data.ids.images import Tag
from ...data.ids.ownership import Ownership, Saved
from ...data.lifecycle.identity import Key
from ...nodes.content import Generated, Points
from ...nodes.groups import grouped
from ...nodes.matrices import matrix, transformed
from ...nodes.terms import Expr, math, vector, xyz
from .color_ops import AXES, space_item

# --- [CONSTANTS] ------------------------------------------------------------------------

TILES: Final = Ownership(kind=bpy.types.Image, key="table", saved=Saved.USED)


# --- [OPERATIONS] -----------------------------------------------------------------------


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

__all__ = ["TILES", "curved", "latticed", "suffixed", "tabled", "tetrahedral"]
