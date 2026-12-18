"""Outline geometry the rebuilds share: Mohreh Italic boolean regressions, affine area/winding equivariance, boolean inclusion-exclusion, and analytic mitered offset laws."""

import gc
from itertools import chain, pairwise, repeat
import math

from fontTools.misc.transform import Transform
from hypothesis import given, strategies
import pytest

from rasm.testing.bench import fixture_cache_filter
from rasm.testing.fonts import probe_font
from rasm.typography.faces.glyphs import Point
from rasm.typography.outlines.measure import perimeter
from rasm.typography.outlines.paths import area, groups, offset, union
from rasm.typography.shaping.runs import Binary

# --- [CONSTANTS] ------------------------------------------------------------------------

_ELL = ((Point(x=0.0, y=0.0), Point(x=240.0, y=0.0), Point(x=240.0, y=80.0), Point(x=90.0, y=80.0), Point(x=90.0, y=320.0), Point(x=0.0, y=320.0)),)
_ELL_AREA = 240.0 * 80.0 + 90.0 * 240.0

_COORD = strategies.floats(min_value=-200.0, max_value=200.0, allow_nan=False)
_EXTENT = strategies.floats(min_value=20.0, max_value=200.0, allow_nan=False)
_RECTANGLE = strategies.tuples(_COORD, _COORD, _EXTENT, _EXTENT)
_BOUNDED = (
    pytest.param(20, id="peak", marks=pytest.mark.limit_memory("8 MB")),
    pytest.param(20, id="leaks", marks=pytest.mark.limit_leaks("0 B", filter_fn=fixture_cache_filter())),
    pytest.param(20, id="objects", marks=pytest.mark.limit_leaked_objects()),
)

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SHAPES]


def _rect(xmin: float, ymin: float, xmax: float, ymax: float, /) -> tuple[tuple[Point, ...], ...]:
    return ((Point(x=xmin, y=ymin), Point(x=xmax, y=ymin), Point(x=xmax, y=ymax), Point(x=xmin, y=ymax)),)


def _mapped(outline: tuple[tuple[Point, ...], ...], matrix: Transform, /) -> tuple[tuple[Point, ...], ...]:
    return tuple(tuple(Point(x=x, y=y, on=point.on) for (x, y), point in zip(matrix.transformPoints(tuple((point.x, point.y) for point in contour)), contour, strict=True)) for contour in outline)


# --- [REGRESSIONS]


def test_offset_grows_an_outline_whose_raw_rim_refuses_the_boolean() -> None:
    """Mohreh Italic's sheared hamza grown by a half stem reaches past every side of the original by the distance and at most the miter limit's four times it, the stroke rim the native union refused before it was simplified on the trace grid."""
    outline = tuple(
        tuple(Point(x=x, y=y, on=on) for x, y, on in contour)
        for contour in (
            (
                (-90.0413818359375, 1936.89013671875, True),
                (-157.8560028076172, 1936.89013671875, False),
                (-207.75071716308594, 1869.0755615234375, False),
                (-181.08322143554688, 1794.8248291015625, True),
                (-162.07447814941406, 1743.8013916015625, True),
                (-149.36181640625, 1709.3712158203125, False),
                (-171.96389770507812, 1678.771484375, False),
                (-202.09288024902344, 1678.771484375, True),
                (-228.10482788085938, 1678.771484375, True),
                (-181.08322143554688, 1549.712158203125, True),
                (245.11264038085938, 1549.712158203125, True),
                (198.09103393554688, 1678.771484375, True),
                (56.0257453918457, 1678.771484375, True),
                (-9.004137992858887, 1678.771484375, False),
                (-44.748207092285156, 1776.8775634765625, False),
                (-22.189058303833008, 1807.830810546875, False),
                (9.004137992858887, 1807.830810546875, True),
                (151.06942749023438, 1807.830810546875, True),
                (104.04781341552734, 1936.89013671875, True),
            ),
            (
                (227.4772186279297, 1136.5223388671875, True),
                (124.05701446533203, 1420.65283203125, True),
                (-134.06161499023438, 1420.65283203125, True),
                (-30.764169692993164, 1136.5223388671875, True),
            ),
            ((743.7144165039062, 1136.5223388671875, True), (640.2942504882812, 1420.65283203125, True), (382.1756286621094, 1420.65283203125, True), (485.5958251953125, 1136.5223388671875, True)),
        )
    )
    distance = 387.17793103448275
    grown = offset(outline, distance)
    (xmin, ymin, xmax, ymax), (left, bottom, right, top) = (
        (min(xs), min(ys), max(xs), max(ys)) for held in (outline, grown) for xs, ys in (([point.x for contour in held for point in contour], [point.y for contour in held for point in contour]),)
    )
    reaches = (xmin - left, ymin - bottom, right - xmax, top - ymax)
    assert all(distance - 1 <= reach <= 4 * distance for reach in reaches), reaches
    assert area(grown) > area(outline)


def test_union_of_near_coincident_seam_parts_keeps_both() -> None:
    """Two Mohreh Italic seam strips sharing an edge within a hundredth of a unit, whose unsnapped union kept 1628 of their 5797 square units."""
    first = (
        (
            Point(x=9066.6669921875, y=258.0),
            Point(x=9066.6669921875, y=-0.0036072274670004845),
            Point(x=9067.3310546875, y=0.0, on=False),
            Point(x=9068.0, y=0.0),
            Point(x=9088.0, y=0.0),
            Point(x=9088.0, y=258.0),
        ),
    )
    second = (
        (
            Point(x=9066.6669921875, y=313.0),
            Point(x=9066.6669921875, y=-1.1368683772161603e-13),
            Point(x=9072.0, y=0.0),
            Point(x=9072.0, y=197.0),
            Point(x=9088.0, y=152.6056365966797),
            Point(x=9088.0, y=258.0),
            Point(x=9072.0, y=258.0),
            Point(x=9072.0, y=313.0),
        ),
    )
    assert area(union(first, second)) == pytest.approx(5797.0, abs=2.0)


# --- [INVARIANTS]


@given(
    sx=strategies.floats(min_value=0.35, max_value=2.5, allow_nan=False),
    sy=strategies.floats(min_value=0.35, max_value=2.5, allow_nan=False),
    shear=strategies.floats(min_value=-1.0, max_value=1.0, allow_nan=False),
    angle=strategies.floats(min_value=-math.pi, max_value=math.pi, allow_nan=False),
    reflect=strategies.sampled_from((-1.0, 1.0)),
    dx=strategies.floats(min_value=-500.0, max_value=500.0, allow_nan=False),
    dy=strategies.floats(min_value=-500.0, max_value=500.0, allow_nan=False),
)
def test_area_scales_by_affine_determinant_and_union_normalizes_winding(sx: float, sy: float, shear: float, angle: float, reflect: float, dx: float, dy: float) -> None:
    """Affine maps scale filled area by `|det(M)|` regardless of reflection, and `union` normalizes reflected contours to counter-clockwise winding."""
    cos_a, sin_a = math.cos(angle), math.sin(angle)
    matrix = Transform(reflect * sx * cos_a, reflect * sx * sin_a, -sy * sin_a + shear * cos_a, sy * cos_a + shear * sin_a, dx, dy)
    det = matrix.xx * matrix.yy - matrix.xy * matrix.yx
    mapped = _mapped(_ELL, matrix)
    assert area(mapped) == pytest.approx(abs(det) * _ELL_AREA, rel=1e-3, abs=2.0)
    normalized = union(mapped)
    assert area(normalized) == pytest.approx(abs(det) * _ELL_AREA, rel=1e-3, abs=2.0)
    assert all(math.fsum(a.x * b.y - a.y * b.x for a, b in pairwise((*contour, contour[0]))) > 0 for contour in normalized)


@given(a=_RECTANGLE, b=_RECTANGLE)
def test_union_satisfies_inclusion_exclusion_and_commutativity_for_rectangles(a: tuple[float, float, float, float], b: tuple[float, float, float, float]) -> None:
    """`union` is commutative, idempotent, and satisfies `A(a U b) + A(a & b) == A(a) + A(b)` against analytic rectangular overlap."""
    (ax, ay, aw, ah), (bx, by, bw, bh) = a, b
    first, second = _rect(ax, ay, ax + aw, ay + ah), _rect(bx, by, bx + bw, by + bh)
    overlap = max(0.0, min(ax + aw, bx + bw) - max(ax, bx)) * max(0.0, min(ay + ah, by + bh) - max(ay, by))
    joined = union(first, second)
    assert area(joined) == pytest.approx(area(union(second, first)), abs=1.0)
    assert area(union(joined, joined)) == pytest.approx(area(joined), abs=1.0)
    assert area(joined) + overlap == pytest.approx(aw * ah + bw * bh, rel=1e-3, abs=2.0)


@given(
    width=strategies.floats(min_value=60.0, max_value=300.0, allow_nan=False),
    height=strategies.floats(min_value=60.0, max_value=300.0, allow_nan=False),
    distance=strategies.floats(min_value=-20.0, max_value=40.0, allow_nan=False),
    angle=strategies.floats(min_value=-math.pi, max_value=math.pi, allow_nan=False),
    reflect=strategies.sampled_from((-1.0, 1.0)),
    dx=strategies.floats(min_value=-300.0, max_value=300.0, allow_nan=False),
    dy=strategies.floats(min_value=-300.0, max_value=300.0, allow_nan=False),
)
def test_offset_matches_analytic_rectangle_growth_and_is_rigid_equivariant(width: float, height: float, distance: float, angle: float, reflect: float, dx: float, dy: float) -> None:
    """Mitered offset grows or shrinks a rectangle to `(w + 2d)(h + 2d)` and commutes with rotations, translations, and reflections."""
    rect = _rect(0.0, 0.0, width, height)
    cos_a, sin_a = math.cos(angle), math.sin(angle)
    rigid = Transform(reflect * cos_a, reflect * sin_a, -sin_a, cos_a, dx, dy)
    grown = offset(rect, distance)
    moved = offset(_mapped(rect, rigid), distance)
    assert area(grown) == pytest.approx((width + 2 * distance) * (height + 2 * distance), rel=1e-2, abs=4.0)
    assert perimeter(grown) == pytest.approx(2 * (width + height + 4 * distance), rel=1e-2, abs=2.0)
    assert area(moved) == pytest.approx(area(grown), rel=1e-2, abs=6.0)


@pytest.mark.parametrize("distance", [0.0, -0.0, -1e-46, 1e-46])
def test_offset_zero_and_float32_underflow_preserve_shape(distance: float) -> None:
    """Zero and float32-subnormal offsets keep the rectangle's exact area rather than letting Skia's `0.0f` stroke erase it on `DIFFERENCE`."""
    rect = _rect(10.0, 20.0, 90.0, 180.0)
    assert area(offset(rect, distance)) == pytest.approx(80.0 * 160.0)


def test_offset_full_erosion_empties_outline() -> None:
    """Eroding past half the shorter side empties the rectangle."""
    assert not offset(_rect(10.0, 20.0, 90.0, 180.0), -45.0)


# --- [MEMORY]


@pytest.fixture(scope="module")
def glyphs() -> tuple[tuple[tuple[Point, ...], ...], ...]:
    """Returns the outline of every probe glyph that fills any area, drawn outside the budgets that read it."""
    binary = Binary(data=probe_font(22, with_features=True)[0])
    return tuple(outline for name in binary.order if (outline := binary.outline(name)) and area(outline) > 0)


@pytest.mark.parametrize("repeats", _BOUNDED)
def test_groups_stay_bounded_and_keep_no_native_path(glyphs: tuple[tuple[tuple[Point, ...], ...], ...], repeats: int) -> None:
    """Fill groups of every probe glyph, taken again and again, peak under 8 MB and keep no native path, contour, or Python object once each result is released and the free lists drained."""
    filled = all(map(groups, chain.from_iterable(repeat(glyphs, repeats))))
    gc.collect()
    assert filled
