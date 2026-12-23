"""Broad-nib sweeps, extrusions and round-pen strokes along quadratic skeletons and outlines."""

lazy from math import remainder

lazy from fontTools.misc.bezierTools import calcQuadraticParameters, splitQuadraticAtT
lazy from fontTools.misc.transform import Offset
lazy import numpy
lazy import pathops
lazy from scipy.special import cosdg, sindg

lazy from rasm.typography.faces.glyphs import Point, traced
lazy from rasm.typography.outlines import paths

# --- [OPERATIONS] -----------------------------------------------------------------------


def _ribbons(outline: tuple[tuple[Point, ...], ...], start: tuple[float, float], end: tuple[float, float], /, *, closed: bool) -> tuple[tuple[tuple[Point, ...], ...], ...]:
    """Areas a straight nib from `start` to `end` sweeps along each segment, moved to `end` and back reversed at `start`, one outline per piece to fix its own winding, a quadratic split where its tangent runs parallel to the nib so no swept piece folds."""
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
        (tuple(Point(x=x, y=y, on=index in {0, len(piece) - 1}) for side in (forward.transformPoints(piece), backward.transformPoints(reversed(piece))) for index, (x, y) in enumerate(side)),)
        for segment in paths.segments(outline, closed=closed)
        for piece in split(segment)
    )


def swept(skeleton: tuple[tuple[Point, ...], ...], width: float, angle: float, /, *, closed: bool = False) -> tuple[tuple[Point, ...], ...]:
    """Returns the outline of a broad nib `width` units wide held at `angle` degrees and drawn along each skeleton contour."""
    degrees = numpy.float64(remainder(angle, 360.0))
    half = (cosdg(degrees) * width / 2, sindg(degrees) * width / 2)
    return paths.union(*_ribbons(skeleton, (-half[0], -half[1]), half, closed=closed))


def extruded(outline: tuple[tuple[Point, ...], ...], vector: tuple[float, float], /) -> tuple[tuple[Point, ...], ...]:
    """Returns the area an outline sweeps moving along a vector, every edge swept by it, the solid a shadow face casts."""
    return paths.union(outline, paths.transformed(outline, Offset(*vector)), *_ribbons(outline, (0.0, 0.0), vector, closed=True))


def monoline(skeleton: tuple[tuple[Point, ...], ...], width: float, /, *, closed: bool = False) -> tuple[tuple[Point, ...], ...]:
    """Returns the outline of a round pen `width` units across drawn along each skeleton contour, its ends and joins the pen's own arcs."""
    path = pathops.Path()
    paths.trace(path.getPen(), skeleton, closed=closed)
    path.stroke(width, pathops.LineCap.ROUND_CAP, pathops.LineJoin.ROUND_JOIN, 1.0)
    path.convertConicsToQuads()
    return paths.union(traced(path.draw))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["extruded", "monoline", "swept"]
