"""Areas, parts, offsets and pen strokes of outlines against closed forms, and shapes skia-pathops once got wrong."""

import math

from fontTools.misc.arrayTools import calcBounds
from fontTools.misc.transform import Identity
from hypothesis import example, given, strategies
import msgspec
import pytest

from rasm.fonts.sources.outlines import Box, Outline, Point

# --- [OPERATIONS] -----------------------------------------------------------------------


def _outline(*contours: tuple[tuple[float, ...], ...]) -> Outline:
    """Outline of contours written as `(x, y)` for a point on the curve and `(x, y, False)` for a control."""
    return Outline(msgspec.convert(contours, tuple[tuple[Point, ...], ...]))


# --- [TESTS] ----------------------------------------------------------------------------


def test_union_of_near_coincident_seam_parts_keeps_both() -> None:
    """Two Mohreh Italic seam strips sharing an edge within a hundredth of a unit, whose unsnapped union kept 1628 of their 5797 square units."""
    first = _outline(((9066.6669921875, 258.0), (9066.6669921875, -0.0036072274670004845), (9067.3310546875, 0.0, False), (9068.0, 0.0), (9088.0, 0.0), (9088.0, 258.0)))
    second = _outline((
        *((9066.6669921875, 313.0), (9066.6669921875, -1.1368683772161603e-13), (9072.0, 0.0), (9072.0, 197.0)),
        *((9088.0, 152.6056365966797), (9088.0, 258.0), (9072.0, 258.0), (9072.0, 313.0)),
    ))
    assert (first | second).area == pytest.approx(5797.0, abs=2.0)


def test_an_island_in_a_ring_is_a_piece_of_its_own_in_the_group_of_the_ring() -> None:
    """A ring keeps its hole as one piece, and a square inside it joins the ring's group alone, as a counter's dot belongs to its letter."""
    drawing = (Box(0, 0, 600, 600).outline - Box(20, 20, 580, 580).outline) + Box(100, 100, 500, 500).outline + Box(620, 0, 680, 60).outline
    assert sorted(piece.area for piece in drawing.pieces) == pytest.approx([60**2, 600**2 - 560**2, 400**2])
    assert [group.area for group in drawing.groups] == pytest.approx([600**2 - 560**2 + 400**2, 60**2])


def test_a_contour_of_controls_alone_curves_through_their_middles() -> None:
    """A TrueType contour without a point on the curve passes halfway between its controls, so four at the corners of a square enclose five sixths of it and touch its sides."""
    round_square = _outline(((0, 0, False), (200, 0, False), (200, 200, False), (0, 200, False)))
    assert (round_square.area, round_square.gap(Box(250, 0, 300, 200).outline)) == pytest.approx((200**2 * 5 / 6, 50.0), rel=1e-3)


def test_offset_grows_an_outline_whose_raw_rim_refuses_the_boolean() -> None:
    """Mohreh Italic's sheared hamza grown by a half stem reaches past every side of the original by the distance and at most the miter limit's four times it, the stroke rim the native union refused before it was simplified on the trace grid."""
    outline = _outline(
        (
            *((-90.0413818359375, 1936.89013671875), (-157.8560028076172, 1936.89013671875, False), (-207.75071716308594, 1869.0755615234375, False)),
            *((-181.08322143554688, 1794.8248291015625), (-162.07447814941406, 1743.8013916015625), (-149.36181640625, 1709.3712158203125, False)),
            *((-171.96389770507812, 1678.771484375, False), (-202.09288024902344, 1678.771484375), (-228.10482788085938, 1678.771484375)),
            *((-181.08322143554688, 1549.712158203125), (245.11264038085938, 1549.712158203125), (198.09103393554688, 1678.771484375)),
            *((56.0257453918457, 1678.771484375), (-9.004137992858887, 1678.771484375, False), (-44.748207092285156, 1776.8775634765625, False)),
            *((-22.189058303833008, 1807.830810546875, False), (9.004137992858887, 1807.830810546875), (151.06942749023438, 1807.830810546875)),
            (104.04781341552734, 1936.89013671875),
        ),
        ((227.4772186279297, 1136.5223388671875), (124.05701446533203, 1420.65283203125), (-134.06161499023438, 1420.65283203125), (-30.764169692993164, 1136.5223388671875)),
        ((743.7144165039062, 1136.5223388671875), (640.2942504882812, 1420.65283203125), (382.1756286621094, 1420.65283203125), (485.5958251953125, 1136.5223388671875)),
    )
    distance = 387.17793103448275
    (xmin, ymin, xmax, ymax), (left, bottom, right, top) = (calcBounds(tuple((point.x, point.y) for contour in held.contours for point in contour)) for held in (outline, outline.offset(distance)))
    reaches = (xmin - left, ymin - bottom, right - xmax, top - ymax)
    assert all(distance - 1 <= reach <= 4 * distance for reach in reaches), reaches


@given(
    width=strategies.floats(min_value=60.0, max_value=300.0),
    height=strategies.floats(min_value=60.0, max_value=300.0),
    distance=strategies.floats(min_value=-20.0, max_value=40.0),
    angle=strategies.floats(min_value=-math.pi, max_value=math.pi),
    reflect=strategies.sampled_from((-1.0, 1.0)),
)
@example(width=80.0, height=160.0, distance=-1e-46, angle=0.0, reflect=1.0)
def test_an_offset_rectangle_grows_by_the_distance_at_each_side_at_any_angle(width: float, height: float, distance: float, angle: float, reflect: float) -> None:
    """A mitered offset fills `(w + 2d)(h + 2d)`, a distance skia-pathops reads as 0 included, whose stroke once erased the drawing."""
    grown = Box(0.0, 0.0, width, height).outline.transformed(Identity.rotate(angle).scale(reflect, 1.0)).offset(distance)
    assert grown.area == pytest.approx((width + 2 * distance) * (height + 2 * distance), rel=1e-2, abs=6.0)


def test_strokes_and_shadows_fill_their_closed_forms() -> None:
    """A round pen draws a stadium and a frame with rounded outer corners, a nib a parallelogram by the sine of its angle to the stroke, and a shadow the sweep of its solid."""
    line, square, nib = _outline(((0, 0), (180, 240))), Box(0, 0, 200, 200).outline, math.degrees(math.atan2(3, 4))
    drawn = (line.stroked(40.0), square.stroked(40.0, closed=True), line.swept(40.0, nib), square.extruded((40.0, -30.0)))
    areas = (300 * 40 + math.pi * 20**2, 240**2 - (4 - math.pi) * 20**2 - 160**2, 300 * 40 * 0.28, 200**2 + 40 * 200 + 30 * 200)
    assert tuple(outline.area for outline in drawn) == pytest.approx(areas, rel=1e-2)


def test_swept_quadratic_splits_at_nib_parallel_tangent_without_self_folding() -> None:
    """A horizontal 120-unit nib swept along `x=300t, y=600t(1-t)` splits at its horizontal apex with zero self-intersection hole and exact analytic Minkowski area `30240 + 2880 + 1920 = 35040`."""
    ribbon = _outline(((0, 0), (150, 300, False), (300, 0))).swept(120.0, 0.0)
    ((_,),) = (piece.contours for piece in ribbon.pieces)
    assert ribbon.area == pytest.approx(35040.0, abs=1.0)
