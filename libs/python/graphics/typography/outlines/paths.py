"""Pen conversion, booleans, pieces, extents, affine maps and stroke offsets over quadratic outlines through skia-pathops."""

from functools import partial, reduce
from typing import Literal
lazy from itertools import chain, groupby, pairwise

import msgspec
lazy from fontTools.misc.arrayTools import insetRect, offsetRect, sectRect, unionRect
lazy from fontTools.misc.transform import Offset, Transform
lazy from fontTools.pens.basePen import AbstractPen, decomposeQuadraticSegment
lazy from fontTools.pens.boundsPen import BoundsPen
lazy from fontTools.pens.pointPen import PointToSegmentPen
lazy from fontTools.pens.roundingPen import RoundingPen
lazy import numpy
lazy import pathops

lazy from rasm.typography.faces.glyphs import draw_points, Point, traced

# --- [TYPES] ----------------------------------------------------------------------------

type Axis = Literal[0, 1]


class Box(msgspec.Struct, frozen=True):
    """Axis-aligned outline extent in font units, the rectangle `fontTools.misc.arrayTools` reads in field order."""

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
    def contour(self) -> tuple[Point, ...]:
        """Counter-clockwise rectangle contour over the extent."""
        return (Point(x=self.xmin, y=self.ymin), Point(x=self.xmax, y=self.ymin), Point(x=self.xmax, y=self.ymax), Point(x=self.xmin, y=self.ymax))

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
        """Translation placing the horizontal outline center at the center of an advance."""
        return Offset(advance / 2 - self.middle[0], 0)

    def band(self, low: float, high: float, /, axis: Axis = 0) -> Box:
        """Returns the extent cut to the span from `low` to `high` along an axis, 0 across and 1 up, the index of its first edge among the fields."""
        return Box(low, self.ymin, high, self.ymax) if axis == 0 else Box(self.xmin, low, self.xmax, high)

    def strips(self, count: int, /, axis: Axis = 0) -> tuple[Box, ...]:
        """Returns `count` equal strips laid across the extent along an axis, left to right or bottom to top."""
        low, high = msgspec.structs.astuple(self)[axis::2]
        edges = (low + index * (high - low) / count for index in range(1, count + 1))
        return tuple(self.band(start, end, axis) for start, end in pairwise(chain((low,), edges)))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PENS]


def _rounded(pen: AbstractPen, /) -> RoundingPen:
    return RoundingPen(pen, roundFunc=lambda value: round(value * 64) / 64)


def trace(pen: AbstractPen, outline: tuple[tuple[Point, ...], ...], /, *, closed: bool = True) -> None:
    """Draws contours into a segment pen on a 1/64-unit grid, an open contour starting at its first point, edges nearer than the grid coinciding, which skia-pathops booleans resolve where near-coincident ones return wrong fills."""
    draw_points(PointToSegmentPen(_rounded(pen)), outline, closed=closed)


def _native(outline: tuple[tuple[Point, ...], ...], /) -> object:
    path = pathops.Path()
    trace(path.getPen(), outline)
    return path


def filled(pen: AbstractPen, outline: tuple[tuple[Point, ...], ...], /) -> None:
    """Draws the nonzero fill with overlaps removed and counter-clockwise outer contours."""
    pathops.simplify(_native(outline), keep_starting_points=False).draw(pen)


def segments(outline: tuple[tuple[Point, ...], ...], /, *, closed: bool = True) -> tuple[tuple[tuple[float, float], ...], ...]:
    """Returns every line as two points and every quadratic as three as the contours are drawn, implied on-curve points explicit, a closed contour ending at its start, one of off-curve points alone starting between its last and first."""
    return tuple(
        (start, *step)
        for contour in outline
        if contour
        for first, implied in ((next((index for index, point in enumerate(contour) if point.on), None), Point(x=(contour[-1].x + contour[0].x) / 2, y=(contour[-1].y + contour[0].y) / 2)),)
        for ring in ((*contour[first:], *contour[:first], *(contour[first : first + 1] if closed else ())) if first is not None else (implied, *contour, implied),)
        for low, high in pairwise(index for index, point in enumerate(ring) if point.on)
        for run in (tuple((point.x, point.y) for point in ring[low : high + 1]),)
        for (*_, start), step in pairwise((run[:1], *(decomposeQuadraticSegment(run[1:]) if len(run) > 2 else (run[1:],))))
    )


# --- [BOOLEANS]


def union(*outlines: tuple[tuple[Point, ...], ...]) -> tuple[tuple[Point, ...], ...]:
    """Returns the nonzero union of outlines, removing overlaps and retraced spurs after simplifying each input."""
    shapes = (pathops.simplify(_native(outline), keep_starting_points=False) for outline in outlines)
    return traced(reduce(lambda held, path: pathops.op(held, path, pathops.PathOp.UNION, keep_starting_points=False), shapes, next(shapes, pathops.Path())).draw)


def combined(a: tuple[tuple[Point, ...], ...], b: tuple[tuple[Point, ...], ...], operation: int, /) -> tuple[tuple[Point, ...], ...]:
    """Returns the native boolean operation of two nonzero-filled outlines."""
    return traced(pathops.op(_native(a), _native(b), operation, keep_starting_points=False).draw)


def pieces(outline: tuple[tuple[Point, ...], ...], /) -> tuple[tuple[tuple[Point, ...], ...], ...]:
    """Splits the union of an outline into connected fills in drawing order, each outer contour with the holes whose smallest enclosing outer it is, an outer enclosing no area no fill."""
    contours = tuple(pathops.simplify(_native(outline), keep_starting_points=False).contours)
    outers = tuple(contour for contour in contours if not contour.clockwise)
    ascending = sorted(outers, key=lambda contour: contour.area)
    owners = tuple((hole, next((outer for outer in ascending if outer.contains(hole.firstPoints[0])), None)) for hole in contours if hole.clockwise)
    return tuple(piece for outer in outers if (piece := traced(partial(pathops.union, (outer, *(hole for hole, owner in owners if owner is outer))))))


def groups(outline: tuple[tuple[Point, ...], ...], /) -> tuple[tuple[tuple[Point, ...], ...], ...]:
    """Returns each outermost fill with the islands inside its exterior, ordered by the outermost fill's area."""
    held = sorted(((piece, box) for piece in pieces(outline) if (box := bounds(piece))), key=lambda row: area(row[0]))
    indices = range(len(held))
    containers = sorted(indices, key=lambda index: area(held[index][0][:1]), reverse=True)
    roots = tuple(
        next(root for root in containers if root == index or (box in held[root][1] and not combined(piece, held[root][0][:1], pathops.PathOp.DIFFERENCE))) for index, (piece, box) in enumerate(held)
    )
    ordered = sorted(indices, key=lambda index: (roots[index], -index))
    return tuple(tuple(*held[member][0] for member in members) for _, members in groupby(ordered, key=roots.__getitem__))


def strip(outline: tuple[tuple[Point, ...], ...], low: float, high: float, /, axis: Axis = 0) -> tuple[tuple[Point, ...], ...]:
    """Returns the outline between two coordinates along an axis, the band reaching one unit past the outline across the other."""
    match bounds(outline):
        case None:
            return ()
        case box:
            return combined(outline, (box.grown(1.0).band(low, high, axis).contour,), pathops.PathOp.INTERSECTION)


# --- [EXTENTS]


def area(outline: tuple[tuple[Point, ...], ...], /, *, pen: AbstractPen | None = None) -> float:
    """Returns the filled area of the outline's union and draws that union when given a pen."""
    shape = pathops.simplify(_native(outline), keep_starting_points=False)
    if pen is not None:
        shape.draw(pen)
    return float(shape.area)


def bounds(outline: tuple[tuple[Point, ...], ...], /) -> Box | None:
    """Returns the curve extent of an outline, `None` for an empty outline."""
    pen = BoundsPen(None)
    trace(pen, outline)
    return Box(*pen.bounds) if pen.bounds else None


def iou(a: tuple[tuple[Point, ...], ...], b: tuple[tuple[Point, ...], ...], /) -> float:
    """Returns intersection over union of two outlines' filled areas, 0 when both are empty."""
    one, two = map(_native, (a, b))
    joined = float(pathops.op(one, two, pathops.PathOp.UNION, keep_starting_points=False).area)
    return float(pathops.op(one, two, pathops.PathOp.INTERSECTION, keep_starting_points=False).area) / joined if joined else 0.0


# --- [TRANSFORMS]


def transformed(outline: tuple[tuple[Point, ...], ...], matrix: tuple[float, float, float, float, float, float], /) -> tuple[tuple[Point, ...], ...]:
    """Maps every point through an affine matrix `(xx, xy, yx, yy, dx, dy)`, a `fontTools.misc.transform.Transform` included, contours reversed under a reflection to keep their winding."""
    mapping = Transform(*matrix)
    return tuple(
        tuple(Point(x=x, y=y, on=point.on) for (x, y), point in zip(mapping.transformPoints((point.x, point.y) for point in ordered), ordered, strict=True))
        for contour in outline
        for ordered in (contour[::-1] if mapping.xx * mapping.yy - mapping.xy * mapping.yx < 0 else contour,)
    )


def offset(outline: tuple[tuple[Point, ...], ...], distance: float, /, *, join: int | None = None, miter_limit: float = 4.0) -> tuple[tuple[Point, ...], ...]:
    """Returns the filled area grown or shrunk by a stroke with the selected corner join, mitered by default."""
    match abs(distance):
        case magnitude if magnitude < numpy.finfo(numpy.float32).smallest_normal:
            return union(outline)
        case magnitude:
            body = pathops.simplify(_native(outline), keep_starting_points=False)
            stroked, rim = pathops.Path(body), pathops.Path()
            stroked.stroke(2 * magnitude, pathops.LineCap.BUTT_CAP, pathops.LineJoin.MITER_JOIN if join is None else join, miter_limit)
            stroked.convertConicsToQuads()
            stroked.draw(_rounded(rim.getPen()))
            return traced(pathops.op(body, rim, pathops.PathOp.UNION if distance > 0 else pathops.PathOp.DIFFERENCE, keep_starting_points=False).draw)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Axis", "Box", "area", "bounds", "combined", "filled", "groups", "iou", "offset", "pieces", "segments", "strip", "trace", "transformed", "union"]
