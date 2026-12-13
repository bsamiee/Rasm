"""Contour topology, dot and counter rebuilds, recording pens, and analytic nib, extrusion, and monoline geometry."""

from collections.abc import Callable
import functools
import math

from expression.collections import seq
from fontTools.pens.areaPen import AreaPen
from fontTools.pens.perimeterPen import PerimeterPen
from fontTools.pens.pointPen import PointToSegmentPen
from fontTools.pens.recordingPen import RecordingPointPen
from hypothesis import given, strategies
import pathops
import pytest

from rasm.testing import settled
from rasm.testing.fonts import draw_ttf
from rasm.typography.faces.declaration import Face, TextNaskh, Values
from rasm.typography.faces.glyphs import Point, recorded, Source
from rasm.typography.faces.importing import imported
from rasm.typography.outlines.measure import perimeter
from rasm.typography.outlines.nib import extruded, monoline, swept
from rasm.typography.outlines.paths import area, pieces
from rasm.typography.rules.fits import Outlines
from rasm.typography.rules.joins import Joins
from rasm.typography.shaping.runs import Binary

# --- [CONSTANTS] ------------------------------------------------------------------------

NASKH = Face(family="Probe", style="Regular", genre=TextNaskh())
BEH = {"uni0628": (600, ((0, 0, 600, 150), (265, -200, 335, -130)))}


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SHAPES]


def _rect(xmin: float, ymin: float, xmax: float, ymax: float, *, cw: bool = False) -> tuple[Point, ...]:
    ccw = (Point(x=xmin, y=ymin), Point(x=xmax, y=ymin), Point(x=xmax, y=ymax), Point(x=xmin, y=ymax))
    return ccw[::-1] if cw else ccw


# --- [CONTOURS_AND_PIECES]


def test_pieces_pairs_holes_with_smallest_outer_and_binary_groups_nested_islands() -> None:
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

    data = draw_ttf({"uni0628": (700, ((0, 0, 600, 600), (200, 200, 400, 400), (620, 0, 680, 60)))}, {0x0628: "uni0628"})
    grouped = Binary(data=data).pieces("uni0628")
    assert len(grouped) == 2
    assert grouped[0][0] == pytest.approx(600.0**2)
    assert grouped[1][0] == pytest.approx(60.0**2)


def test_all_off_curve_and_implicit_midpoint_quadratic_contours_match_fonttools_pens() -> None:
    """All-off-curve closed contours and consecutive quadratic controls match independent `fontTools` `AreaPen` and `PerimeterPen` measurements."""
    all_off = ((Point(x=0.0, y=0.0, on=False), Point(x=200.0, y=0.0, on=False), Point(x=200.0, y=200.0, on=False), Point(x=0.0, y=200.0, on=False)),)
    area_pen, perim_pen = AreaPen(None), PerimeterPen()
    contour = RecordingPointPen()
    contour.beginPath()
    seq.iter(lambda point: contour.addPoint((point.x, point.y), None))(all_off[0])
    contour.endPath()
    contour.replay(PointToSegmentPen(area_pen))
    contour.replay(PointToSegmentPen(perim_pen))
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


# --- [OUTLINE_REBUILDS]


@pytest.mark.parametrize(
    "name, dots, expected_count, elongation",
    [
        pytest.param("uni06CC", ((150, -220, 210, -160), (290, -220, 350, -160)), 3, 1.0, id="narrow-dots-not-spurs"),
        pytest.param("uni062A", ((190, 250, 310, 300),), 2, 2.4, id="two-dot-dash-not-round"),
        pytest.param("uni062B", ((180, 250, 240, 310), (250, 250, 310, 310)), 3, 1.0, id="redrawn-dots-apart"),
    ],
)
def test_outlines_preserve_dot_topology_and_shape(
    arabic_probe: functools.partial[bytes],
    rebuilt: functools.partial[Source],
    outers: Callable[[Source, str], tuple[tuple[float, float], ...]],
    name: str,
    dots: tuple[tuple[int, int, int, int], ...],
    expected_count: int,
    elongation: float,
) -> None:
    """Narrow dots survive spur-cutting, enlarged dots remain separate, and a two-dot dash retains its shape."""
    body = (0, 0, 500, 150)
    source = rebuilt(NASKH, arabic_probe(BEH | {name: (500, (body,)), f"{name}.medi": (500, (body, *dots))}), Outlines)
    measured = outers(source, f"{name}.medi")
    assert len(measured) == expected_count
    assert measured[0][1] == pytest.approx(elongation, rel=0.02)


def test_floor_holds_each_side_of_a_letter_apart(arabic_probe: functools.partial[bytes], rebuilt: functools.partial[Source]) -> None:
    """A flourish drawn 10 units over a beh's body rises off it while the dot under the body stays at -200, as Shabtab's crescent and star do, never dragged through the body as one group."""
    glyphs = BEH | {"uni0628.medi": (600, ((0, 0, 600, 150), (200, 160, 400, 200), (265, -200, 335, -130)))}
    path = pathops.Path()
    rebuilt(NASKH, arabic_probe(glyphs), Outlines).drawn("uni0628.medi").draw(path.getPen())
    dot, body, flourish = sorted((contour.bounds for contour in path.contours), key=lambda bounds: bounds[1])
    assert (dot[1], body[1:4:2]) == (pytest.approx(-200, abs=1), (0, 150))
    assert flourish[1] > 160
    assert flourish[3] - flourish[1] == pytest.approx(40, abs=1)


def test_join_bridge_leaves_a_dot_inside_the_band_apart(arabic_probe: functools.partial[bytes], rebuilt: functools.partial[Source]) -> None:
    """A final jeem's dot inside the band height near its joining edge stays a dot, the bridge running from the stroke at the edge, as Abnus ExtraBold's `ج` and `ن` keep theirs."""
    glyphs = BEH | {"uni0628.medi": (600, ((0, 0, 600, 150),)), **dict.fromkeys(("uni062C", "uni062C.fina"), (600, ((480, 0, 600, 150), (0, -300, 600, -200), (420, 30, 460, 90))))}
    source = rebuilt(NASKH, arabic_probe(glyphs), Joins)
    assert len(pieces(source.drawn("uni062C.fina").contours)) == 3


def test_outlines_snaps_straight_art_drops_slivers_and_opens_narrow_counters(arabic_probe: functools.partial[bytes]) -> None:
    """Straight-art vertices within `snap` collapse to their run mean, slivers under `sliver * upm` drop, and narrow letter counters widen to `opened * upm`."""
    slivered = arabic_probe({"uni0628": (600, ((0, 0, 600, 150), (100, 250, 102, 260)))})
    cleaned = settled(Outlines(snap=0.01, sliver=0.005).applied(settled(imported(slivered, NASKH, frozendict()))))
    assert len(pieces(cleaned.drawn("uni0628").contours)) == 1

    jittered = settled(imported(draw_ttf({"uni0628": (600, (((0, 0), (600, 3), (597, 150), (2, 148)),))}, {0x0628: "uni0628"}), NASKH, frozendict()))
    snapped = settled(Outlines(snap=0.01).applied(jittered))
    assert len({round(pt.x, 3) for contour in snapped.drawn("uni0628").contours for pt in contour}) == 2
    assert len({round(pt.y, 3) for contour in snapped.drawn("uni0628").contours for pt in contour}) == 2

    face = Face(family="Probe", style="Regular", genre=TextNaskh(), values=Values(counter=0.08))
    ring = (((0, 0), (400, 0), (400, 400), (0, 400)), ((180, 180), (180, 220), (220, 220), (220, 180)))
    base = settled(imported(draw_ttf(BEH | {"uni0645": (500, ring)}, {0x0628: "uni0628", 0x0645: "uni0645"}), face, frozendict()))
    opened = settled(Outlines(opened=0.08, letters=(0x0645,)).applied(base))
    inner_contour = min(opened.drawn("uni0645").contours, key=lambda contour: max(pt.x for pt in contour) - min(pt.x for pt in contour))
    hole_width = max(pt.x for pt in inner_contour) - min(pt.x for pt in inner_contour)
    assert hole_width == pytest.approx(80.0, abs=1.5)
