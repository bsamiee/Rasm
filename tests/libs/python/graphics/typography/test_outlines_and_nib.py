"""Quadratic contour topology, nested piece/group containment, recording pens, broad-nib sweeping with tangent splitting, extrusions, and monoline strokes."""

import functools
import math

from fontTools.pens.areaPen import AreaPen
from fontTools.pens.perimeterPen import PerimeterPen
from fontTools.pens.pointPen import PointToSegmentPen
from fontTools.pens.recordingPen import RecordingPointPen
from hypothesis import given, settings, strategies
import pytest

from rasm_typography import area, Binary, extruded, monoline, perimeter, pieces, Point, recorded, swept

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SHAPES]


def _rect(xmin: float, ymin: float, xmax: float, ymax: float, *, cw: bool = False) -> tuple[Point, ...]:
    ccw = (Point(x=xmin, y=ymin), Point(x=xmax, y=ymin), Point(x=xmax, y=ymax), Point(x=xmin, y=ymax))
    return ccw[::-1] if cw else ccw


# --- [CONTOURS_AND_PIECES]


def test_pieces_pairs_holes_with_smallest_outer_and_binary_groups_nested_islands(font: functools.partial[bytes]) -> None:
    """`pieces` keeps a donut as one piece and splits a nested bullseye into outer ring + inner island, while `Binary.pieces` groups nested islands with their enclosing ring."""
    donut = (_rect(0, 0, 400, 400), _rect(100, 100, 300, 300, cw=True))
    donut_pieces = pieces(donut)
    assert len(donut_pieces) == 1
    assert area(donut_pieces[0]) == pytest.approx(400.0**2 - 200.0**2)

    bullseye = (_rect(0, 0, 600, 600), _rect(100, 100, 500, 500, cw=True), _rect(200, 200, 400, 400))
    split = sorted(map(area, pieces(bullseye)))
    assert len(split) == 2
    assert split == pytest.approx([200.0**2, 600.0**2 - 400.0**2])

    degenerate = ((Point(x=0.0, y=0.0), Point(x=100.0, y=0.0), Point(x=0.0, y=0.0)),)
    assert not pieces(degenerate)

    data = font({"uni0628": (700, ((0, 0, 600, 600), (200, 200, 400, 400), (620, 0, 680, 60)))}, {0x0628: "uni0628"})
    grouped = Binary(data=data).pieces("uni0628")
    assert len(grouped) == 2
    assert grouped[0][0] == pytest.approx(600.0**2)
    assert grouped[1][0] == pytest.approx(60.0**2)


def test_all_off_curve_and_implicit_midpoint_quadratic_contours_match_fonttools_pens() -> None:
    """All-off-curve closed contours and consecutive quadratic controls match independent `fontTools` `AreaPen` and `PerimeterPen` measurements."""
    all_off = ((Point(x=0.0, y=0.0, on=False), Point(x=200.0, y=0.0, on=False), Point(x=200.0, y=200.0, on=False), Point(x=0.0, y=200.0, on=False)),)
    area_pen, perim_pen = AreaPen(None), PerimeterPen()
    for pen in (area_pen, perim_pen):
        pt_pen = PointToSegmentPen(pen)
        pt_pen.beginPath()
        for pt in all_off[0]:
            pt_pen.addPoint((pt.x, pt.y), None)
        pt_pen.endPath()
    assert area(all_off) == pytest.approx(abs(area_pen.value), rel=1e-3, abs=1.0)
    assert perimeter(all_off) == pytest.approx(perim_pen.value, rel=1e-3, abs=1.0)

    rec = RecordingPointPen()
    rec.beginPath()
    rec.addPoint((0.0, 0.0), "line")
    rec.addPoint((100.0, 50.0), None)
    rec.addPoint((200.0, 0.0), "qcurve")
    rec.endPath()
    assert recorded(rec) == ((Point(x=0.0, y=0.0), Point(x=100.0, y=50.0, on=False), Point(x=200.0, y=0.0)),)


# --- [NIB_SWEEP]


@settings(max_examples=35, deadline=None)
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
    skeleton = ((Point(x=0.0, y=0.0), Point(x=length * math.cos(rad), y=length * math.sin(rad))),)
    ribbon = swept(skeleton, width, nib_deg)
    assert area(ribbon) == pytest.approx(length * width * abs(math.sin(math.radians(delta_deg))), rel=1e-2, abs=4.0)
    assert perimeter(ribbon) == pytest.approx(2 * (length + width), rel=1e-2, abs=2.0)


def test_swept_quadratic_splits_at_nib_parallel_tangent_without_self_folding() -> None:
    """A horizontal 120-unit nib swept along `x=300t, y=600t(1-t)` splits at its horizontal apex with zero self-intersection hole and exact analytic Minkowski area `30240 + 2880 + 1920 = 35040`."""
    arch = ((Point(x=0.0, y=0.0), Point(x=150.0, y=300.0, on=False), Point(x=300.0, y=0.0)),)
    ribbon = swept(arch, 120.0, 0.0)
    parts = pieces(ribbon)
    assert len(parts) == 1
    assert len(parts[0]) == 1
    assert area(ribbon) == pytest.approx(35040.0, abs=1.0)


def test_swept_closed_contour_includes_closing_edge() -> None:
    """`swept(..., closed=True)` sweeps the closing segment from last vertex back to first, strictly exceeding `closed=False`."""
    triangle = ((Point(x=0.0, y=0.0), Point(x=200.0, y=0.0), Point(x=100.0, y=200.0)),)
    assert area(swept(triangle, 30.0, 45.0, closed=True)) > area(swept(triangle, 30.0, 45.0, closed=False))


# --- [EXTRUSION_AND_MONOLINE]


@settings(max_examples=35, deadline=None)
@given(
    width=strategies.floats(min_value=40.0, max_value=250.0, allow_nan=False),
    height=strategies.floats(min_value=40.0, max_value=250.0, allow_nan=False),
    dx=strategies.floats(min_value=-180.0, max_value=180.0, allow_nan=False),
    dy=strategies.floats(min_value=-180.0, max_value=180.0, allow_nan=False),
)
def test_extruded_rectangle_matches_analytic_shadow_area(width: float, height: float, dx: float, dy: float) -> None:
    """Extruding an axis-aligned rectangle `(w, h)` along `(dx, dy)` yields exact area `w*h + |dx|*h + |dy|*w`."""
    shadow = extruded((_rect(0.0, 0.0, width, height),), (dx, dy))
    assert area(shadow) == pytest.approx(width * height + abs(dx) * height + abs(dy) * width, rel=1e-2, abs=6.0)


@settings(max_examples=35, deadline=None)
@given(
    length=strategies.floats(min_value=40.0, max_value=350.0, allow_nan=False),
    angle=strategies.floats(min_value=-math.pi, max_value=math.pi, allow_nan=False),
    width=strategies.floats(min_value=15.0, max_value=90.0, allow_nan=False),
)
def test_monoline_open_segment_matches_analytic_stadium_area_and_perimeter(length: float, angle: float, width: float) -> None:
    """A round pen of diameter `w` drawn along a segment of length `L` forms a stadium of area `L*w + pi*(w/2)^2` and perimeter `2*L + pi*w`."""
    skeleton = ((Point(x=0.0, y=0.0), Point(x=length * math.cos(angle), y=length * math.sin(angle))),)
    stroked = monoline(skeleton, width, closed=False)
    assert area(stroked) == pytest.approx(length * width + math.pi * (width / 2) ** 2, rel=1e-2, abs=6.0)
    assert perimeter(stroked) == pytest.approx(2 * length + math.pi * width, rel=1e-2, abs=3.0)


def test_monoline_closed_square_matches_analytic_rounded_frame_area() -> None:
    """A round pen of width `w < S` along a closed square of side `S` produces one frame piece with an inner hole and exact rounded-corner area."""
    side, width = 200.0, 40.0
    frame = monoline((_rect(0.0, 0.0, side, side),), width, closed=True)
    parts = pieces(frame)
    assert len(parts) == 1
    assert len(parts[0]) == 2
    expected = (side + width) ** 2 - (4.0 - math.pi) * (width / 2) ** 2 - (side - width) ** 2
    assert area(frame) == pytest.approx(expected, rel=1e-2, abs=6.0)
