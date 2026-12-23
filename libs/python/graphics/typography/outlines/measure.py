"""Stroke width, perimeter, counter width, moments, signed gap, strip coverage and stroke-targeted offsets over quadratic outlines."""

lazy import math

import msgspec
lazy from fontTools.pens.perimeterPen import PerimeterPen
lazy from fontTools.pens.statisticsPen import StatisticsPen
lazy import numpy
lazy from numpy.typing import NDArray
lazy from pathops import PathOp
lazy from scipy.optimize import minimize_scalar
lazy from shapely import build_area, distance, from_ragged_array, GeometryType, linestrings, maximum_inscribed_circle, MultiPolygon, node, points, Polygon, STRtree

lazy from rasm.typography.faces.glyphs import Point
lazy from rasm.typography.outlines import paths

# --- [TYPES] ----------------------------------------------------------------------------


class Moments(msgspec.Struct, frozen=True, kw_only=True):
    """Outline center of mass, principal axis direction in degrees within [-90, 90], and elongation, the spread along that axis over the spread across it."""

    centre: tuple[float, float]
    angle: float
    elongation: float


# --- [OPERATIONS] -----------------------------------------------------------------------


def perimeter(outline: tuple[tuple[Point, ...], ...], /) -> float:
    """Returns the edge length of the outline's union."""
    pen = PerimeterPen()
    paths.filled(pen, outline)
    return float(pen.value)


def stroke(outline: tuple[tuple[Point, ...], ...], /) -> float:
    """Returns the mean stroke width as twice the area over the perimeter, 0 for the empty outline."""
    pen = PerimeterPen()
    area = paths.area(outline, pen=pen)
    return 2 * area / float(pen.value) if pen.value else 0.0


def restroked(outline: tuple[tuple[Point, ...], ...], pen: float, /) -> tuple[tuple[Point, ...], ...]:
    """Returns a geometric offset locally fitting the requested mean stroke, an empty outline kept empty.

    Fits squared stroke error between the outline's erosion radius and outward growth by the target pen. Topology changes can leave the closest local fit short of the target.
    """
    match paths.bounds(outline):
        case None:
            return ()
        case _:
            fit = minimize_scalar(lambda distance: (stroke(paths.offset(outline, distance)) - pen) ** 2, bounds=(-inradius(outline), pen))
            return paths.offset(outline, float(fit.x))


def counters(outline: tuple[tuple[Point, ...], ...], /) -> tuple[tuple[tuple[Point, ...], ...], ...]:
    """Returns bounded empty regions, retaining filled islands and nested holes with their original curves."""
    holes = paths.union(*((hole,) for _, *holes in paths.pieces(outline) for hole in holes))
    return paths.pieces(paths.combined(holes, outline, PathOp.DIFFERENCE))


def moments(outline: tuple[tuple[Point, ...], ...], /) -> Moments:
    """Returns the center of mass, principal axis, and elongation of the outline's filled area from its first and second moments, an elongation infinite for a filled line."""
    pen = StatisticsPen()
    paths.filled(pen, outline)
    middle, spread = (pen.varianceX + pen.varianceY) / 2, math.hypot((pen.varianceX - pen.varianceY) / 2, pen.covariance)
    return Moments(
        centre=(float(pen.meanX), float(pen.meanY)),
        angle=math.degrees(0.5 * math.atan2(2 * pen.covariance, pen.varianceX - pen.varianceY)),
        elongation=math.sqrt((middle + spread) / (middle - spread)) if middle > spread else math.inf,
    )


def _flattened(outline: tuple[tuple[Point, ...], ...], /) -> tuple[NDArray[numpy.float64], NDArray[numpy.intp]]:
    """Flattens each outline segment within a quarter unit, retaining the offsets of each segment."""
    held = numpy.array(
        tuple(segment if len(segment) == 3 else (segment[0], ((segment[0][0] + segment[1][0]) / 2, (segment[0][1] + segment[1][1]) / 2), segment[1]) for segment in paths.segments(outline)),
        dtype=numpy.float64,
    ).reshape(-1, 3, 2)
    steps = numpy.maximum(1, numpy.ceil(numpy.sqrt(numpy.hypot(*(held[:, 0] - 2 * held[:, 1] + held[:, 2]).T)))).astype(numpy.intp)
    samples = steps + 1
    runs = numpy.repeat(numpy.arange(len(held), dtype=numpy.intp), samples)
    offsets = numpy.cumulative_sum(samples, include_initial=True)
    t = ((numpy.arange(len(runs)) - offsets[runs]) / steps[runs])[:, None]
    start, control, end = held[runs].transpose(1, 0, 2)
    samples = (1 - t) ** 2 * start + 2 * t * (1 - t) * control + t**2 * end
    return samples, offsets


def _linework(samples: NDArray[numpy.float64], offsets: NDArray[numpy.intp], /) -> NDArray[numpy.object_]:
    """Join the sampled segments without bridging discontinuities in the outline."""
    return from_ragged_array(GeometryType.MULTILINESTRING, samples, (offsets, numpy.array((0, offsets.size - 1))))


def inradius(outline: tuple[tuple[Point, ...], ...], /) -> float:
    """Returns the largest inscribed circle's radius, 0 for edges enclosing no area, retaining holes and islands, the union's edges noded where flattening crosses them."""
    match build_area(node(_linework(*_flattened(paths.union(outline))))).item():
        case Polygon() | MultiPolygon() as filled:
            return float(maximum_inscribed_circle(filled, tolerance=0.25).length)
        case _:
            return 0.0


def gap(a: tuple[tuple[Point, ...], ...], b: tuple[tuple[Point, ...], ...], /, axis: paths.Axis | None = None) -> float:
    """Returns the signed distance between two outlines, nearest or along an axis, negated as the overlap depth, infinite where they never face.

    Args:
        a: First outline.
        b: Second outline.
        axis: Axis the distance runs along, `None` for the nearest separation in any direction.

    Returns:
        The separation for disjoint outlines, the boolean intersection run only where their flattened extents meet within the flattening tolerance, else the negative radius of the largest circle inside their intersection.
    """
    (one, first_offsets), (two, second_offsets) = map(_flattened, (a, b))
    low = numpy.stack((one.min(axis=0, initial=math.inf), two.min(axis=0, initial=math.inf)))
    high = numpy.stack((one.max(axis=0, initial=-math.inf), two.max(axis=0, initial=-math.inf)))
    overlap = paths.combined(a, b, PathOp.INTERSECTION) if (low <= high[::-1] + 0.25).all() else ()
    match overlap, axis:
        case (), _ if not one.size or not two.size:
            return math.inf
        case (), None:
            return float(distance(_linework(one, first_offsets), _linework(two, second_offsets)).item())
        case (), (0 | 1) as direction:
            return min(_axis_distance(one, two, second_offsets, direction), _axis_distance(two, one, first_offsets, direction))
        case intersection, _:
            return -inradius(intersection)


def _axis_distance(vertices: NDArray[numpy.float64], target: NDArray[numpy.float64], offsets: NDArray[numpy.intp], axis: paths.Axis, /) -> float:
    across = 1 - axis
    interior = numpy.delete(numpy.arange(len(target) - 1), offsets[1:-1] - 1)
    starts = interior[target[interior, across] != target[interior + 1, across]]
    edges = numpy.stack((target[starts], target[starts + 1]), axis=1)
    spans = edges[:, :, across]
    projected = numpy.asarray(linestrings(numpy.stack((spans, numpy.zeros_like(spans)), axis=-1)), dtype=numpy.object_)
    vertex, edge = STRtree(projected).query(points(vertices[:, across], 0))
    start, end = edges[edge].transpose(1, 0, 2)
    slope = (end[:, axis] - start[:, axis]) / (end[:, across] - start[:, across])
    return float(numpy.min(numpy.abs(vertices[vertex, axis] - start[:, axis] - (vertices[vertex, across] - start[:, across]) * slope), initial=math.inf))


def column_coverage(outline: tuple[tuple[Point, ...], ...], box: paths.Box, columns: int, /, axis: paths.Axis = 0) -> tuple[float, ...]:
    """Returns the filled fraction of each of `columns` equal strips laid across a box along an axis, left to right or bottom to top."""
    return tuple(paths.area(paths.combined(outline, (strip.contour,), PathOp.INTERSECTION)) / (strip.width * strip.height) for strip in box.strips(columns, axis))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Moments", "column_coverage", "counters", "gap", "inradius", "moments", "perimeter", "restroked", "stroke"]
