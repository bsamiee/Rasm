"""Filled shapes of closed quadratic contours: booleans, pieces, extents, stroke widths, offsets, gaps and pen strokes, over skia-pathops, shapely and fontTools."""

from functools import cached_property, partial, reduce
from math import remainder
from typing import Literal, Self
lazy from collections.abc import Callable
lazy from itertools import chain, groupby, pairwise
lazy import math

import msgspec
lazy from expression.collections import seq
lazy from fontTools.misc.arrayTools import insetRect, offsetRect, sectRect, unionRect
lazy from fontTools.misc.bezierTools import calcQuadraticParameters, splitQuadraticAtT
lazy from fontTools.misc.transform import Offset, Transform
lazy from fontTools.pens.basePen import AbstractPen, decomposeQuadraticSegment
lazy from fontTools.pens.boundsPen import BoundsPen
lazy from fontTools.pens.cu2quPen import Cu2QuPen
lazy from fontTools.pens.perimeterPen import PerimeterPen
lazy from fontTools.pens.pointPen import PointToSegmentPen, SegmentToPointPen
lazy from fontTools.pens.recordingPen import RecordingPointPen
lazy from fontTools.pens.roundingPen import RoundingPen
lazy from fontTools.pens.statisticsPen import StatisticsPen
lazy import numpy
lazy from numpy.typing import NDArray
lazy import pathops
lazy from scipy.optimize import minimize_scalar
lazy from scipy.special import cosdg, sindg
lazy from shapely import build_area, distance, from_ragged_array, GeometryType, linestrings, maximum_inscribed_circle, MultiPolygon, node, points, Polygon, STRtree

# --- [TYPES] ----------------------------------------------------------------------------

type Axis = Literal[0, 1]


class Point(msgspec.Struct, frozen=True, kw_only=True, array_like=True):
    """Contour point, off-curve points quadratic controls."""

    x: float
    y: float
    on: bool = True


class Box(msgspec.Struct, frozen=True):
    """Axis-aligned extent in font units, the rectangle `fontTools.misc.arrayTools` reads in field order. An axis is 0 across and 1 up."""

    xmin: float
    ymin: float
    xmax: float
    ymax: float

    @property
    def width(self) -> float:
        """Horizontal extent."""
        return self.xmax - self.xmin

    @property
    def height(self) -> float:
        """Vertical extent."""
        return self.ymax - self.ymin

    @property
    def middle(self) -> tuple[float, float]:
        """Center point."""
        return ((self.xmin + self.xmax) / 2, (self.ymin + self.ymax) / 2)

    @property
    def outline(self) -> Outline:
        """Rectangle filling the extent."""
        return Outline(((Point(x=self.xmin, y=self.ymin), Point(x=self.xmax, y=self.ymin), Point(x=self.xmax, y=self.ymax), Point(x=self.xmin, y=self.ymax)),))

    def __and__(self, other: Box, /) -> Box | None:
        """Returns the shared extent of two boxes, `None` where they share no area."""
        match sectRect(msgspec.structs.astuple(self), msgspec.structs.astuple(other)):
            case (True, rect):
                return Box(*rect)
            case _:
                return None

    def __or__(self, other: Box, /) -> Box:
        """Returns the extent holding both boxes."""
        return Box(*unionRect(msgspec.structs.astuple(self), msgspec.structs.astuple(other)))

    def __contains__(self, other: Box, /) -> bool:
        """Whether a box fits inside this extent, including shared edges."""
        return self.xmin <= other.xmin and other.xmax <= self.xmax and self.ymin <= other.ymin and other.ymax <= self.ymax

    def grown(self, distance: float, /) -> Box:
        """Returns the extent moved out by a distance on every side, in for a negative one."""
        return Box(*insetRect(msgspec.structs.astuple(self), -distance, -distance))

    def shifted(self, dx: float, dy: float, /) -> Box:
        """Returns the extent translated by a vector."""
        return Box(*offsetRect(msgspec.structs.astuple(self), dx, dy))

    def centered(self, advance: float, /) -> Transform:
        """Returns the translation placing the horizontal center at the center of an advance."""
        return Offset(advance / 2 - self.middle[0], 0)

    def band(self, low: float, high: float, /, axis: Axis = 0) -> Box:
        """Returns the extent cut to the span from `low` to `high` along an axis."""
        return Box(low, self.ymin, high, self.ymax) if axis == 0 else Box(self.xmin, low, self.xmax, high)

    def strips(self, count: int, /, axis: Axis = 0) -> tuple[Box, ...]:
        """Returns `count` equal strips laid across the extent along an axis, left to right or bottom to top."""
        low, high = msgspec.structs.astuple(self)[axis::2]
        edges = (low + index * (high - low) / count for index in range(1, count + 1))
        return tuple(self.band(start, end, axis) for start, end in pairwise(chain((low,), edges)))


class Outline(msgspec.Struct, frozen=True, dict=True):
    """Closed contours filled by the nonzero rule, or the open skeleton a pen stroke follows. Points are kept as given, and booleans and measures read them on a 1/64 unit grid, where skia-pathops resolves near-coincident edges."""

    contours: tuple[tuple[Point, ...], ...] = ()

    # --- [CONSTRUCTION]

    @classmethod
    def of(cls, drawing: Callable[[AbstractPen], object], /) -> Self:
        """Reads what a function draws on a segment pen, cubic segments converted to quadratics within one unit."""
        recording = RecordingPointPen()
        drawing(Cu2QuPen(SegmentToPointPen(recording), max_err=1.0, all_quadratic=True))
        return cls(
            tuple(
                tuple(Point(x=float(x), y=float(y), on=kind is not None) for _, ((x, y), kind, *_), _ in group)
                for adding, group in groupby(recording.value, key=lambda entry: entry[0] == "addPoint")
                if adding
            )
        )

    @classmethod
    def union(cls, *outlines: Outline) -> Self:
        """Returns the union of any number of outlines with overlaps and retraced spurs removed, a single one cleaned of its own."""
        fills = (outline.fill for outline in outlines)
        return cls.of(reduce(lambda held, fill: pathops.op(held, fill, pathops.PathOp.UNION, keep_starting_points=False), fills, next(fills, pathops.Path())).draw)

    def draw(self, pen: AbstractPen, /, *, closed: bool = True) -> None:
        """Draws the contours on a segment pen, an open contour starting at its first point."""
        native = PointToSegmentPen(pen)

        def trace(contour: tuple[Point, ...], /) -> None:
            native.beginPath()
            seq.iter(lambda item: native.addPoint(item[0], item[1]))(
                ((point.x, point.y), None if not point.on else "move" if not closed and not index else "line" if before.on else "qcurve")
                for index, (before, point) in enumerate(pairwise(chain(contour[-1:], contour)))
            )
            native.endPath()

        seq.iter(trace)(self.contours)

    def __bool__(self) -> bool:
        """Whether the outline holds any contour."""
        return bool(self.contours)

    # --- [BOOLEANS]

    def _path(self) -> pathops.Path:  # type: ignore[no-any-unimported]
        path = pathops.Path()
        self.draw(_rounded(path.getPen()))
        return path

    @cached_property
    def fill(self) -> pathops.Path:  # type: ignore[no-any-unimported]
        """Filled area as a skia-pathops path, its overlaps removed and its outer contours counter-clockwise."""
        return pathops.simplify(self._path(), keep_starting_points=False)

    def _combined(self, other: Outline, operation: int, /) -> Outline:
        return Outline.of(pathops.op(self._path(), other._path(), operation, keep_starting_points=False).draw)

    def __add__(self, other: Outline, /) -> Outline:
        """Returns the contours of both outlines, overlaps kept."""
        return Outline(self.contours + other.contours)

    def __or__(self, other: Outline, /) -> Outline:
        """Returns the area either outline fills."""
        return Outline.union(self, other)

    def __and__(self, other: Outline, /) -> Outline:
        """Returns the area both outlines fill."""
        return self._combined(other, pathops.PathOp.INTERSECTION)

    def __sub__(self, other: Outline, /) -> Outline:
        """Returns the area this outline fills and the other leaves open."""
        return self._combined(other, pathops.PathOp.DIFFERENCE)

    def overlap(self, other: Outline, /) -> float:
        """Returns the shared area over the joint area of two outlines, 0 when both are empty."""
        joint = (self | other).area
        return (self & other).area / joint if joint else 0.0

    # --- [PARTS]

    @cached_property
    def pieces(self) -> tuple[Outline, ...]:
        """Connected fills in drawing order, each outer contour with the holes whose smallest enclosing outer it is, an outer enclosing no area no fill."""
        contours = tuple(self.fill.contours)
        outers = tuple(contour for contour in contours if not contour.clockwise)
        ascending = sorted(outers, key=lambda contour: contour.area)
        owners = tuple((hole, next((outer for outer in ascending if outer.contains(hole.firstPoints[0])), None)) for hole in contours if hole.clockwise)
        return tuple(piece for outer in outers if (piece := Outline.of(partial(pathops.union, (outer, *(hole for hole, owner in owners if owner is outer))))))

    @cached_property
    def groups(self) -> tuple[Outline, ...]:
        """Each outermost fill with the islands inside its exterior, by descending area of the group."""
        held = sorted(((piece, box, Outline(piece.contours[:1])) for piece in self.pieces for box in (piece.bounds,) if box), key=lambda row: row[0].area)
        containers = sorted(range(len(held)), key=lambda index: held[index][2].area, reverse=True)
        roots = tuple(next(root for root in containers if root == index or (box in held[root][1] and not piece - held[root][2])) for index, (piece, box, _) in enumerate(held))
        members = groupby(sorted(range(len(held)), key=lambda index: (roots[index], -index)), key=roots.__getitem__)
        return tuple(sorted((sum((held[index][0] for index in group), start=Outline()) for _, group in members), key=lambda group: group.area, reverse=True))

    @cached_property
    def counters(self) -> tuple[Outline, ...]:
        """Enclosed open areas, filled islands and the holes inside them kept apart."""
        holes = Outline.union(*(Outline((hole,)) for piece in self.pieces for hole in piece.contours[1:]))
        return (holes - self).pieces

    def strip(self, low: float, high: float, /, axis: Axis = 0) -> Outline:
        """Returns the part between two coordinates along an axis."""
        return self & self.bounds.grown(1.0).band(low, high, axis).outline if self.bounds else Outline()

    def segments(self, /, *, closed: bool = True) -> tuple[tuple[tuple[float, float], ...], ...]:
        """Returns every line as two points and every quadratic as three as the contours are drawn, implied on-curve points explicit, a closed contour ending at its start, one of off-curve points alone starting between its last and first."""
        return tuple(
            (start, *step)
            for contour in self.contours
            if contour
            for first, implied in ((next((index for index, point in enumerate(contour) if point.on), None), Point(x=(contour[-1].x + contour[0].x) / 2, y=(contour[-1].y + contour[0].y) / 2)),)
            for ring in ((*contour[first:], *contour[:first], *(contour[first : first + 1] if closed else ())) if first is not None else (implied, *contour, implied),)
            for low, high in pairwise(index for index, point in enumerate(ring) if point.on)
            for run in (tuple((point.x, point.y) for point in ring[low : high + 1]),)
            for (*_, start), step in pairwise((run[:1], *(decomposeQuadraticSegment(run[1:]) if len(run) > 2 else (run[1:],))))
        )

    # --- [MEASURES]

    @cached_property
    def bounds(self) -> Box | None:
        """Extent of the curves, `None` for an empty outline."""
        pen = BoundsPen(None)
        self.draw(_rounded(pen))
        return Box(*pen.bounds) if pen.bounds else None

    @cached_property
    def area(self) -> float:
        """Filled area."""
        return float(self.fill.area)

    @cached_property
    def perimeter(self) -> float:
        """Edge length of the filled area."""
        pen = PerimeterPen()
        self.fill.draw(pen)
        return float(pen.value)

    @property
    def stroke(self) -> float:
        """Mean stroke width, twice the area over the perimeter, 0 for an empty outline."""
        return 2 * self.area / self.perimeter if self.perimeter else 0.0

    @cached_property
    def _statistics(self) -> StatisticsPen:
        pen = StatisticsPen()
        self.fill.draw(pen)
        return pen

    @property
    def centroid(self) -> tuple[float, float]:
        """Center of mass of the filled area."""
        return float(self._statistics.meanX), float(self._statistics.meanY)

    @property
    def angle(self) -> float:
        """Direction of the longest spread of the filled area in degrees within [-90, 90]."""
        return math.degrees(0.5 * math.atan2(2 * self._statistics.covariance, self._statistics.varianceX - self._statistics.varianceY))

    @property
    def elongation(self) -> float:
        """Spread of the filled area along `angle` over the spread across it, infinite for a filled line."""
        pen = self._statistics
        middle, spread = (pen.varianceX + pen.varianceY) / 2, math.hypot((pen.varianceX - pen.varianceY) / 2, pen.covariance)
        return math.sqrt((middle + spread) / (middle - spread)) if middle > spread else math.inf

    @cached_property
    def samples(self) -> tuple[NDArray[numpy.float64], NDArray[numpy.intp]]:
        """Points along each segment within a quarter unit of its curve, with the offsets of each segment."""
        held = numpy.array(
            tuple(segment if len(segment) == 3 else (segment[0], ((segment[0][0] + segment[1][0]) / 2, (segment[0][1] + segment[1][1]) / 2), segment[1]) for segment in self.segments()),
            dtype=numpy.float64,
        ).reshape(-1, 3, 2)
        steps = numpy.maximum(1, numpy.ceil(numpy.sqrt(numpy.hypot(*(held[:, 0] - 2 * held[:, 1] + held[:, 2]).T)))).astype(numpy.intp)
        counts = steps + 1
        runs = numpy.repeat(numpy.arange(len(held), dtype=numpy.intp), counts)
        offsets = numpy.cumulative_sum(counts, include_initial=True)
        t = ((numpy.arange(len(runs)) - offsets[runs]) / steps[runs])[:, None]
        start, control, end = held[runs].transpose(1, 0, 2)
        return (1 - t) ** 2 * start + 2 * t * (1 - t) * control + t**2 * end, offsets

    @cached_property
    def region(self) -> Polygon | MultiPolygon:
        """Filled area as a shapely geometry within a quarter unit of its curves, empty for edges enclosing none."""
        match build_area(node(_linework(*Outline.union(self).samples))).item():
            case Polygon() | MultiPolygon() as filled:
                return filled
            case _:
                return Polygon()

    @cached_property
    def inradius(self) -> float:
        """Radius of the largest circle the filled area holds, 0 for edges enclosing no area."""
        match self.region:
            case filled if not filled.is_empty:
                return float(maximum_inscribed_circle(filled, tolerance=0.25).length)
            case _:
                return 0.0

    def gap(self, other: Outline, /, axis: Axis | None = None) -> float:
        """Returns the signed distance between two outlines, nearest or along an axis, negated as the overlap depth, infinite where they never face.

        Args:
            other: Second outline.
            axis: Axis the distance runs along, `None` for the nearest separation in any direction.

        Returns:
            The separation for disjoint outlines, the boolean intersection run only where their sampled extents meet within the sampling tolerance, else the negative radius of the largest circle inside their intersection.
        """
        (one, first_offsets), (two, second_offsets) = self.samples, other.samples
        low = numpy.stack((one.min(axis=0, initial=math.inf), two.min(axis=0, initial=math.inf)))
        high = numpy.stack((one.max(axis=0, initial=-math.inf), two.max(axis=0, initial=-math.inf)))
        shared = self & other if (low <= high[::-1] + 0.25).all() else Outline()
        match bool(shared), axis:
            case True, _:
                return -shared.inradius
            case _ if not one.size or not two.size:
                return math.inf
            case _, None:
                return float(distance(_linework(one, first_offsets), _linework(two, second_offsets)).item())
            case _, direction:
                return min(_axis_distance(one, two, second_offsets, direction), _axis_distance(two, one, first_offsets, direction))

    def densities(self, box: Box, columns: int, /, axis: Axis = 0) -> tuple[float, ...]:
        """Returns the filled share of each of `columns` equal strips laid across a box along an axis, left to right or bottom to top."""
        return tuple(self.region.intersection(strip.outline.region).area / (strip.width * strip.height) for strip in box.strips(columns, axis))

    # --- [CHANGES]

    def transformed(self, matrix: tuple[float, float, float, float, float, float], /) -> Outline:
        """Maps every point through an affine matrix `(xx, xy, yx, yy, dx, dy)`, a `fontTools.misc.transform.Transform` included, contours reversed under a reflection to keep their winding."""
        mapping = Transform(*matrix)
        return Outline(
            tuple(
                tuple(Point(x=x, y=y, on=point.on) for (x, y), point in zip(mapping.transformPoints((point.x, point.y) for point in ordered), ordered, strict=True))
                for contour in self.contours
                for ordered in (contour[::-1] if mapping.xx * mapping.yy - mapping.xy * mapping.yx < 0 else contour,)
            )
        )

    def shifted(self, dx: float, dy: float = 0.0, /) -> Outline:
        """Returns the outline translated by a vector."""
        return self.transformed(Offset(dx, dy))

    def offset(self, distance: float, /, *, join: int | None = None, miter_limit: float = 4.0) -> Outline:
        """Returns the filled area grown by a distance, or shrunk by a negative one, with a `pathops.LineJoin` at its corners, mitered by default."""
        match abs(distance):
            case magnitude if magnitude < numpy.finfo(numpy.float32).smallest_normal:
                return Outline.union(self)
            case magnitude:
                stroked, rim = pathops.Path(self.fill), pathops.Path()
                stroked.stroke(2 * magnitude, pathops.LineCap.BUTT_CAP, pathops.LineJoin.MITER_JOIN if join is None else join, miter_limit)
                stroked.convertConicsToQuads()
                stroked.draw(_rounded(rim.getPen()))
                return Outline.of(pathops.op(self.fill, rim, pathops.PathOp.UNION if distance > 0 else pathops.PathOp.DIFFERENCE, keep_starting_points=False).draw)

    def restroked(self, width: float, /) -> Outline:
        """Returns the offset whose mean stroke width comes nearest to a width, searched from full erosion to growth by the width. A change of topology can leave it short of the target."""
        match self.bounds:
            case None:
                return Outline()
            case _:
                fit = minimize_scalar(lambda distance: (self.offset(distance).stroke - width) ** 2, bounds=(-self.inradius, width))
                return self.offset(float(fit.x))

    # --- [PENS]

    def _ribbons(self, start: tuple[float, float], end: tuple[float, float], /, *, closed: bool) -> tuple[Outline, ...]:
        """Areas a straight nib from `start` to `end` sweeps along each segment, one outline per piece to fix its own winding, a quadratic split where its tangent runs parallel to the nib so no swept piece folds."""
        nx, ny = end[0] - start[0], end[1] - start[1]
        forward, backward = Offset(*end), Offset(*start)

        def split(segment: tuple[tuple[float, float], ...], /) -> tuple[tuple[tuple[float, float], ...], ...]:
            match segment:
                case first, control, last:
                    (ax, ay), (bx, by), _ = calcQuadraticParameters(first, control, last)
                    bend = 2 * (ax * ny - ay * nx)
                    at = (by * nx - bx * ny) / bend if bend else 0.0
                    return tuple(tuple((float(x), float(y)) for x, y in piece) for piece in splitQuadraticAtT(first, control, last, at)) if 0.0 < at < 1.0 else (segment,)
                case _:
                    return (segment,)

        return tuple(
            Outline((
                tuple(Point(x=x, y=y, on=index in {0, len(piece) - 1}) for side in (forward.transformPoints(piece), backward.transformPoints(reversed(piece))) for index, (x, y) in enumerate(side)),
            ))
            for segment in self.segments(closed=closed)
            for piece in split(segment)
        )

    def swept(self, width: float, angle: float, /, *, closed: bool = False) -> Outline:
        """Returns the stroke of a broad nib `width` units wide held at `angle` degrees and drawn along each contour."""
        degrees = numpy.float64(remainder(angle, 360.0))
        half = (cosdg(degrees) * width / 2, sindg(degrees) * width / 2)
        return Outline.union(*self._ribbons((-half[0], -half[1]), half, closed=closed))

    def stroked(self, width: float, /, *, closed: bool = False) -> Outline:
        """Returns the stroke of a round pen `width` units across drawn along each contour."""
        path = pathops.Path()
        self.draw(_rounded(path.getPen()), closed=closed)
        path.stroke(width, pathops.LineCap.ROUND_CAP, pathops.LineJoin.ROUND_JOIN, 1.0)
        path.convertConicsToQuads()
        return Outline.union(Outline.of(path.draw))

    def extruded(self, vector: tuple[float, float], /) -> Outline:
        """Returns the area the outline sweeps moving along a vector, the solid a shadow face casts."""
        return Outline.union(self, self.shifted(*vector), *self._ribbons((0.0, 0.0), vector, closed=True))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _rounded(pen: AbstractPen, /) -> RoundingPen:
    return RoundingPen(pen, roundFunc=lambda value: round(value * 64) / 64)


def _linework(samples: NDArray[numpy.float64], offsets: NDArray[numpy.intp], /) -> NDArray[numpy.object_]:
    """Joins the sampled segments without bridging discontinuities in the outline."""
    return from_ragged_array(GeometryType.MULTILINESTRING, samples, (offsets, numpy.array((0, offsets.size - 1))))


def _axis_distance(vertices: NDArray[numpy.float64], target: NDArray[numpy.float64], offsets: NDArray[numpy.intp], axis: Axis, /) -> float:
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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Box", "Outline", "Point"]
