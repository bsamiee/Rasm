"""Areas, booleans, parts, offsets and pen strokes of outlines against closed forms, fontTools' own pens, and shapes skia-pathops once got wrong."""

from itertools import chain, pairwise, repeat
import math

from fontTools.misc.arrayTools import calcBounds
from fontTools.misc.transform import Transform
from fontTools.pens.areaPen import AreaPen
from fontTools.pens.perimeterPen import PerimeterPen
from hypothesis import given, strategies
import pytest

from rasm.testing.fonts import probe_font
from rasm.typography.compiled import CompiledFont
from rasm.typography.sources.outlines import Outline, Point

# --- [VALUES] ---------------------------------------------------------------------------

_ELL = Outline(((Point(x=0.0, y=0.0), Point(x=240.0, y=0.0), Point(x=240.0, y=80.0), Point(x=90.0, y=80.0), Point(x=90.0, y=320.0), Point(x=0.0, y=320.0)),))
_ELL_AREA = 240.0 * 80.0 + 90.0 * 240.0

_COORD = strategies.floats(min_value=-200.0, max_value=200.0, allow_nan=False)
_EXTENT = strategies.floats(min_value=20.0, max_value=200.0, allow_nan=False)
_RECTANGLE = strategies.tuples(_COORD, _COORD, _EXTENT, _EXTENT)

# --- [FIXTURES] -------------------------------------------------------------------------


def _rect(xmin: float, ymin: float, xmax: float, ymax: float, /, *, hole: bool = False) -> Outline:
    corners = (Point(x=xmin, y=ymin), Point(x=xmax, y=ymin), Point(x=xmax, y=ymax), Point(x=xmin, y=ymax))
    return Outline((corners[::-1] if hole else corners,))


def _mapped(outline: Outline, matrix: Transform, /) -> Outline:
    """Maps the points alone, leaving a reflected contour wound the other way."""
    return Outline(
        tuple(
            tuple(Point(x=x, y=y, on=point.on) for (x, y), point in zip(matrix.transformPoints(tuple((point.x, point.y) for point in contour)), contour, strict=True)) for contour in outline.contours
        )
    )


@pytest.fixture(scope="module")
def contours() -> tuple[tuple[tuple[Point, ...], ...], ...]:
    """Returns the contours of every probe glyph that fills any area, drawn outside the budget that reads them."""
    font = CompiledFont(data=probe_font(22, with_features=True)[0])
    return tuple(outline.contours for name in font.order if (outline := font.outline(name)).area > 0)


# --- [TESTS] ----------------------------------------------------------------------------

# --- [BOOLEANS]


def test_union_of_near_coincident_seam_parts_keeps_both() -> None:
    """Two Mohreh Italic seam strips sharing an edge within a hundredth of a unit, whose unsnapped union kept 1628 of their 5797 square units."""
    first = Outline((
        (
            Point(x=9066.6669921875, y=258.0),
            Point(x=9066.6669921875, y=-0.0036072274670004845),
            Point(x=9067.3310546875, y=0.0, on=False),
            Point(x=9068.0, y=0.0),
            Point(x=9088.0, y=0.0),
            Point(x=9088.0, y=258.0),
        ),
    ))
    second = Outline((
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
    ))
    assert (first | second).area == pytest.approx(5797.0, abs=2.0)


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
    assert mapped.area == pytest.approx(abs(det) * _ELL_AREA, rel=1e-3, abs=2.0)
    normalized = Outline.union(mapped)
    assert normalized.area == pytest.approx(abs(det) * _ELL_AREA, rel=1e-3, abs=2.0)
    assert all(math.fsum(a.x * b.y - a.y * b.x for a, b in pairwise((*contour, contour[0]))) > 0 for contour in normalized.contours)


@given(a=_RECTANGLE, b=_RECTANGLE)
def test_booleans_satisfy_inclusion_exclusion_for_rectangles(a: tuple[float, float, float, float], b: tuple[float, float, float, float]) -> None:
    """Union, intersection and difference of two rectangles fill the areas their shared rectangle gives, in either order."""
    (ax, ay, aw, ah), (bx, by, bw, bh) = a, b
    first, second = _rect(ax, ay, ax + aw, ay + ah), _rect(bx, by, bx + bw, by + bh)
    overlap = max(0.0, min(ax + aw, bx + bw) - max(ax, bx)) * max(0.0, min(ay + ah, by + bh) - max(ay, by))
    whole = aw * ah + bw * bh - overlap
    assert (first | second).area == pytest.approx(whole, rel=1e-3, abs=2.0)
    assert (second | first).area == pytest.approx(whole, rel=1e-3, abs=2.0)
    assert (first & second).area == pytest.approx(overlap, rel=1e-3, abs=2.0)
    assert (first - second).area == pytest.approx(aw * ah - overlap, rel=1e-3, abs=2.0)


@pytest.mark.limit_memory("8 MB")
def test_repeated_glyph_grouping_stays_within_memory_budget(contours: tuple[tuple[tuple[Point, ...], ...], ...]) -> None:
    """Grouping every probe glyph twenty times over, each time from a fresh outline, stays within the peak memory budget."""
    assert all(Outline(glyph).groups for glyph in chain.from_iterable(repeat(contours, 20)))


# --- [PARTS]


def test_a_ring_is_one_piece_and_an_island_inside_it_another() -> None:
    """A ring keeps its hole as one piece, and a square inside the ring is a piece of its own but of the ring's group, as a counter's dot belongs to its letter."""
    ring = _rect(0, 0, 400, 400) + _rect(100, 100, 300, 300, hole=True)
    assert [piece.area for piece in ring.pieces] == pytest.approx([400.0**2 - 200.0**2])

    target = _rect(0, 0, 600, 600) + _rect(20, 20, 580, 580, hole=True) + _rect(100, 100, 500, 500) + _rect(620, 0, 680, 60)
    assert sorted(piece.area for piece in target.pieces) == pytest.approx([60.0**2, 600.0**2 - 560.0**2, 400.0**2])
    assert [group.area for group in target.groups] == pytest.approx([600.0**2 - 560.0**2 + 400.0**2, 60.0**2])
    assert not Outline(((Point(x=0.0, y=0.0), Point(x=100.0, y=0.0), Point(x=0.0, y=0.0)),)).pieces


def test_off_curve_contours_measure_as_fonttools_pens_do() -> None:
    """A closed contour of off-curve points alone, its on-curve points implied halfway between them, has the area and perimeter fontTools' own pens read."""
    circle = Outline(((Point(x=0.0, y=0.0, on=False), Point(x=200.0, y=0.0, on=False), Point(x=200.0, y=200.0, on=False), Point(x=0.0, y=200.0, on=False)),))
    area, perimeter = AreaPen(None), PerimeterPen()
    circle.draw(area)
    circle.draw(perimeter)
    assert circle.area == pytest.approx(abs(area.value), rel=1e-3, abs=1.0)
    assert circle.perimeter == pytest.approx(perimeter.value, rel=1e-3, abs=1.0)
    assert Outline.of(circle.draw).area == pytest.approx(circle.area, rel=1e-3)


# --- [OFFSETS]


def test_offset_grows_an_outline_whose_raw_rim_refuses_the_boolean() -> None:
    """Mohreh Italic's sheared hamza grown by a half stem reaches past every side of the original by the distance and at most the miter limit's four times it, the stroke rim the native union refused before it was simplified on the trace grid."""
    outline = Outline(
        tuple(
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
                (
                    (743.7144165039062, 1136.5223388671875, True),
                    (640.2942504882812, 1420.65283203125, True),
                    (382.1756286621094, 1420.65283203125, True),
                    (485.5958251953125, 1136.5223388671875, True),
                ),
            )
        )
    )
    distance = 387.17793103448275
    grown = outline.offset(distance)
    (xmin, ymin, xmax, ymax), (left, bottom, right, top) = (calcBounds(tuple((point.x, point.y) for contour in held.contours for point in contour)) for held in (outline, grown))
    reaches = (xmin - left, ymin - bottom, right - xmax, top - ymax)
    assert all(distance - 1 <= reach <= 4 * distance for reach in reaches), reaches
    assert grown.area > outline.area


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
    grown, moved = (outline.offset(distance) for outline in (rect, _mapped(rect, rigid)))
    assert grown.area == pytest.approx((width + 2 * distance) * (height + 2 * distance), rel=1e-2, abs=4.0)
    assert grown.perimeter == pytest.approx(2 * (width + height + 4 * distance), rel=1e-2, abs=2.0)
    assert moved.area == pytest.approx(grown.area, rel=1e-2, abs=6.0)


@pytest.mark.parametrize("distance", [0.0, -0.0, -1e-46, 1e-46])
def test_offset_zero_and_float32_underflow_preserve_shape(distance: float) -> None:
    """Zero and float32-subnormal offsets keep the rectangle's exact area rather than letting Skia's `0.0f` stroke erase it on `DIFFERENCE`."""
    assert _rect(10.0, 20.0, 90.0, 180.0).offset(distance).area == pytest.approx(80.0 * 160.0)


def test_offset_full_erosion_empties_outline() -> None:
    """Eroding past half the shorter side empties the rectangle."""
    assert not _rect(10.0, 20.0, 90.0, 180.0).offset(-45.0)


# --- [PENS]


@given(
    length=strategies.floats(min_value=60.0, max_value=400.0, allow_nan=False),
    seg_deg=strategies.floats(min_value=-180.0, max_value=180.0, allow_nan=False),
    delta_deg=strategies.floats(min_value=12.0, max_value=168.0, allow_nan=False),
    width=strategies.floats(min_value=15.0, max_value=100.0, allow_nan=False),
)
def test_swept_straight_segment_matches_analytic_parallelogram_area_and_perimeter(length: float, seg_deg: float, delta_deg: float, width: float) -> None:
    """Sweeping a nib of width `w` at angle `a` along a segment of length `L` at angle `t` forms a parallelogram of area `L * w * |sin(t - a)|` and perimeter `2 * (L + w)`."""
    nib_deg = seg_deg + delta_deg
    rad = math.radians(seg_deg)
    skeleton = Outline(((Point(x=0.0, y=0.0), Point(x=length * math.cos(rad), y=length * math.sin(rad))),))
    ribbon = skeleton.swept(width, nib_deg)
    assert ribbon.area == pytest.approx(length * width * abs(math.sin(math.radians(delta_deg))), rel=1e-2, abs=4.0)
    assert ribbon.perimeter == pytest.approx(2 * (length + width), rel=1e-2, abs=2.0)


def test_swept_quadratic_splits_at_nib_parallel_tangent_without_self_folding() -> None:
    """A horizontal 120-unit nib swept along `x=300t, y=600t(1-t)` splits at its horizontal apex with zero self-intersection hole and exact analytic Minkowski area `30240 + 2880 + 1920 = 35040`."""
    arch = Outline(((Point(x=0.0, y=0.0), Point(x=150.0, y=300.0, on=False), Point(x=300.0, y=0.0)),))
    ribbon = arch.swept(120.0, 0.0)
    ((_,),) = (piece.contours for piece in ribbon.pieces)
    assert ribbon.area == pytest.approx(35040.0, abs=1.0)


def test_swept_closed_contour_includes_closing_edge() -> None:
    """`swept(..., closed=True)` sweeps the closing segment from last vertex back to first, strictly exceeding `closed=False`."""
    triangle = Outline(((Point(x=0.0, y=0.0), Point(x=200.0, y=0.0), Point(x=100.0, y=200.0)),))
    assert triangle.swept(30.0, 45.0, closed=True).area > triangle.swept(30.0, 45.0, closed=False).area


@given(
    width=strategies.floats(min_value=40.0, max_value=250.0, allow_nan=False),
    height=strategies.floats(min_value=40.0, max_value=250.0, allow_nan=False),
    dx=strategies.floats(min_value=-180.0, max_value=180.0, allow_nan=False),
    dy=strategies.floats(min_value=-180.0, max_value=180.0, allow_nan=False),
)
def test_extruded_rectangle_matches_analytic_shadow_area(width: float, height: float, dx: float, dy: float) -> None:
    """Extruding an axis-aligned rectangle `(w, h)` along `(dx, dy)` yields exact area `w*h + |dx|*h + |dy|*w`."""
    shadow = _rect(0.0, 0.0, width, height).extruded((dx, dy))
    assert shadow.area == pytest.approx(width * height + abs(dx) * height + abs(dy) * width, rel=1e-2, abs=6.0)


@given(
    length=strategies.floats(min_value=40.0, max_value=350.0, allow_nan=False),
    angle=strategies.floats(min_value=-math.pi, max_value=math.pi, allow_nan=False),
    width=strategies.floats(min_value=15.0, max_value=90.0, allow_nan=False),
)
def test_round_pen_stroke_of_open_segment_matches_analytic_stadium_area_and_perimeter(length: float, angle: float, width: float) -> None:
    """A round pen of diameter `w` drawn along a segment of length `L` forms a stadium of area `L*w + pi*(w/2)^2` and perimeter `2*L + pi*w`."""
    skeleton = Outline(((Point(x=0.0, y=0.0), Point(x=length * math.cos(angle), y=length * math.sin(angle))),))
    stroked = skeleton.stroked(width)
    assert stroked.area == pytest.approx(length * width + math.pi * (width / 2) ** 2, rel=1e-2, abs=6.0)
    assert stroked.perimeter == pytest.approx(2 * length + math.pi * width, rel=1e-2, abs=3.0)


def test_round_pen_stroke_of_closed_square_matches_analytic_rounded_frame_area() -> None:
    """A round pen of width `w < S` along a closed square of side `S` produces one frame piece with an inner hole and exact rounded-corner area."""
    side, width = 200.0, 40.0
    frame = _rect(0.0, 0.0, side, side).stroked(width, closed=True)
    ((_, _),) = (piece.contours for piece in frame.pieces)
    expected = (side + width) ** 2 - (4.0 - math.pi) * (width / 2) ** 2 - (side - width) ** 2
    assert frame.area == pytest.approx(expected, rel=1e-2, abs=6.0)
