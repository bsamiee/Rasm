"""Digits, tails, cleanup, marks, joins, scale and word ligatures, each step drawn alone over a probe font."""

from collections.abc import Callable
import copy

import pytest

from rasm.fonts.builds import Build, drawn, Step
from rasm.fonts.corpora import Corpus
from rasm.fonts.faces import Face, Proportions
from rasm.fonts.opentype import OpenTypeFont
from rasm.fonts.scripts.languages import Coverage
from rasm.fonts.sources.glyphs import Anchor, Source
from rasm.fonts.sources.importing import imported
from rasm.fonts.sources.outlines import Box, Outline, Point
from rasm.records.faults import Reason
from rasm.testing.fonts import draw_ttf
from rasm.testing.outcomes import refused, settled

# --- [VALUES] ---------------------------------------------------------------------------

NASKH = Face(family="Probe", style="Regular", coverage=Coverage(texts=Corpus(prose=frozendict(fa=()))))
BEH = {"uni0628": (600, ((0, 0, 600, 150), (265, -200, 335, -130)))}
DIGITS = {
    "uni0627": (300, ((100, 0, 200, 700),)),
    "uni06F0": (400, ((100, 100, 300, 300),)),
    "uni06F1": (500, ((200, 0, 300, 600),)),
    "uni06F2": (500, ((240, 0, 260, 600),)),
    "uni06F3": (600, ((50, 0, 550, 120), (50, 0, 170, 600))),
    "uni06F4": (500, ((100, 0, 220, 600), (100, 300, 420, 420))),
    "uni0660": (400, ((50, 50, 350, 350),)),
    "uni0661": (500, ((50, 0, 450, 600),)),
    "uni0664": (500, ((100, 0, 400, 120), (280, 0, 400, 600))),
}

# --- [OPERATIONS] -----------------------------------------------------------------------


def _box(source: Source, name: str, /) -> Box:
    box = source.bounds(name)
    assert box is not None, name
    return box


# --- [TESTS] ----------------------------------------------------------------------------

# --- [LETTERS]


def test_digits_shares_persian_drawings_restrokes_outlier_and_scales_zero(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """An Arabic digit takes the Persian drawing of its value apart from the four the two languages draw differently, a stroke a fifth of the others' moves toward their median pen, and the zero is 0.3 stem heights wide."""
    face, data = copy.replace(NASKH, proportions=Proportions(zero_width=0.30)), draw_ttf(DIGITS)
    before, after = settled(imported(OpenTypeFont(data=data), face)), stepped(face, data, Step.DIGITS)
    one, four = (after.drawn(arabic).outline.overlap(after.drawn(persian).outline) for arabic, persian in (("uni0661", "uni06F1"), ("uni0664", "uni06F4")))
    assert one > 0.99 > four
    assert after.drawn("uni06F2").outline.stroke > 2.0 * before.drawn("uni06F2").outline.stroke
    assert _box(after, "uni06F0").width == pytest.approx(210.0, abs=2.0)


@pytest.mark.parametrize("proportional", [False, True])
def test_digits_keep_one_width_under_tnum_and_their_own_under_pnum(stepped: Callable[[Face, bytes, Step], Source], *, proportional: bool) -> None:
    """Either kind is the default a face asks for, and both are reached from it for every digit of both languages, past the stale `tnum` of the original, whose `ss01` in the same lookup stays."""
    glyphs = DIGITS | {"uni06F1.old": (500, ((200, 0, 280, 600),)), **dict.fromkeys("AB", (500, ((50, 0, 450, 600),)))}
    features = "lookup shared { sub uni06F1 by uni06F1.old; sub A by B; } shared;\nfeature tnum { lookup shared; } tnum;\nfeature ss01 { lookup shared; } ss01;"
    face = copy.replace(NASKH, proportions=Proportions(proportional_digits=proportional))
    font = settled(Build.of(stepped(face, draw_ttf(glyphs, features=features), Step.DIGITS))).font
    tabular, own, default = ([font.shaped(digit, features=dict.fromkeys(tags, 1)).width for digit in "۰۱۲۳۴٠١٤"] for tags in (("tnum",), ("pnum",), ()))
    assert len(set(tabular)) == 1
    assert own[1] < own[3]
    assert default == (own if proportional else tabular)
    assert font.shaped("A", features={"ss01": True}).names == ("B",)


def test_tails_compresses_long_final_tail_shifts_dots_and_anchors_and_skips_short_or_initial() -> None:
    """A final beh 1200 units wide is drawn at the one stem height the face asks for, its advance, dot and anchor with it, while a short one, one that joins the letter after it, and a letter without a tail stay as drawn."""
    glyphs = {
        "uni0627": (300, ((100, 0, 200, 700),)),
        "uni0627.fina": (1200, ((0, 0, 1200, 120),)),
        "uni0628": (500, ((0, 0, 500, 120), (210, -200, 280, -130))),
        "uni0628.init": (1200, ((0, 0, 1200, 120), (500, -200, 570, -130))),
        "uni0628.fina": (1200, ((0, 0, 1200, 120), (1080, 120, 1200, 300), (500, -200, 570, -130))),
    }
    loaded = settled(imported(OpenTypeFont(data=draw_ttf(glyphs)), copy.replace(NASKH, proportions=Proportions(tail_length=1.0))))
    before = loaded.replaced(copy.replace(loaded.named["uni0628.fina"], anchors=(Anchor(name="top", x=600.0, y=350.0),)))
    after = settled(drawn(before, steps=(Step.TAILS,)))
    assert (_box(after, "uni0628.fina").width, after.named["uni0628.fina"].advance) == pytest.approx((700.0, 700.0), abs=1.0)
    assert len(after.drawn("uni0628.fina").outline.pieces) == 2
    (anchor,) = after.named["uni0628.fina"].anchors
    assert anchor.x < 600.0
    untouched = ("uni0628", "uni0628.init", "uni0627.fina")
    assert [after.bounds(name) for name in untouched] == [before.bounds(name) for name in untouched]


# --- [CLEANUP]


@pytest.mark.parametrize(
    "name, dots, expected_count, elongation",
    [
        pytest.param("uni06CC", ((150, -220, 210, -160), (290, -220, 350, -160)), 3, 1.0, id="narrow-dots-not-spurs"),
        pytest.param("uni062A", ((190, 250, 310, 300),), 2, 2.4, id="two-dot-dash-not-round"),
        pytest.param("uni062B", ((180, 250, 240, 310), (250, 250, 310, 310)), 3, 1.0, id="redrawn-dots-apart"),
    ],
)
def test_outlines_preserve_dot_topology_and_shape(
    stepped: Callable[[Face, bytes, Step], Source], name: str, dots: tuple[tuple[int, int, int, int], ...], expected_count: int, elongation: float
) -> None:
    """Narrow dots survive spur-cutting, enlarged dots remain separate, and a two-dot dash retains its shape."""
    body = (0, 0, 500, 150)
    pieces = stepped(NASKH, draw_ttf(BEH | {name: (500, (body,)), f"{name}.medi": (500, (body, *dots))}), Step.CLEANUP).drawn(f"{name}.medi").outline.pieces
    assert len(pieces) == expected_count
    assert min(pieces, key=lambda piece: piece.area).elongation == pytest.approx(elongation, rel=0.02)


def test_floor_holds_each_side_of_a_letter_apart(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """A flourish drawn 10 units over a beh's body rises off it while the dot under the body stays at -200, as Shabtab's crescent and star do, never dragged through the body as one group."""
    glyphs = BEH | {"uni0628.medi": (600, ((0, 0, 600, 150), (200, 160, 400, 200), (265, -200, 335, -130)))}
    pieces = stepped(NASKH, draw_ttf(glyphs), Step.CLEANUP).drawn("uni0628.medi").outline.pieces
    dot, body, flourish = sorted((box for piece in pieces if (box := piece.bounds)), key=lambda box: box.ymin)
    assert (body.ymin, body.ymax) == (0, 150)
    assert (dot.ymin, flourish.height) == pytest.approx((-200, 40), abs=1)
    assert flourish.ymin > 160


def test_outlines_snaps_straight_art_drops_slivers_and_opens_narrow_counters(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """Points of straight art within the snap distance collapse to their run mean, slivers under the sliver stroke drop, and narrow letter counters widen to the counter width."""

    def cleaned(name: str, proportions: Proportions, data: bytes, /) -> Outline:
        return stepped(copy.replace(NASKH, proportions=proportions), data, Step.CLEANUP).drawn(name).outline

    slivered = cleaned("uni0628", Proportions(sliver=0.005), draw_ttf({"uni0628": (600, ((0, 0, 600, 150), (100, 250, 102, 260)))}))
    assert len(slivered.pieces) == 1

    (snapped,) = cleaned("uni0628", Proportions(snap=0.01), draw_ttf({"uni0628": (600, (((0, 0), (600, 3), (597, 150), (2, 148)),))})).contours
    assert (len({round(point.x, 3) for point in snapped}), len({round(point.y, 3) for point in snapped})) == (2, 2)

    ring = (((0, 0), (400, 0), (400, 400), (0, 400)), ((180, 180), (180, 220), (220, 220), (220, 180)))
    opened = cleaned("uni0645", Proportions(counter_width=0.08), draw_ttf(BEH | {"uni0645": (500, ring)}))
    (counter,) = (box for void in opened.counters if (box := void.bounds))
    assert counter.width == pytest.approx(80.0, abs=1.5)


# --- [MARKS]


def test_marks_synthesizes_all_eight_recipes_opens_narrow_ring() -> None:
    """Every missing mark is drawn from the face's own letters at zero advance, one of each shape with the tanwin in two strokes and the sign of three dots in three, a mark Unicode names small is smaller than its full form, and a nearly closed sukun opens."""
    glyphs = BEH | {
        "uni0627": (300, ((100, 0, 200, 700),)),
        "uni0648": (400, ((100, 100, 300, 350),)),
        "uni0633": (600, ((0, 0, 600, 200),)),
        "uni0633.medi": (600, ((0, 0, 600, 120), (50, 120, 150, 300), (250, 120, 350, 300), (450, 120, 550, 300))),
        "uni064E": (0, ((-80, 0, 80, 60),)),
        "uni0652": (0, ((-100, 0, 100, 200),)),
    }
    loaded = settled(imported(OpenTypeFont(data=draw_ttf(glyphs)), copy.replace(NASKH, proportions=Proportions(sukun_counter=0.5))))
    narrow = Outline((
        (Point(x=-100.0, y=0.0), Point(x=100.0, y=0.0), Point(x=100.0, y=200.0), Point(x=-100.0, y=200.0)),
        (Point(x=-10.0, y=90.0), Point(x=-10.0, y=110.0), Point(x=10.0, y=110.0), Point(x=10.0, y=90.0)),
    ))
    after = settled(drawn(loaded.replaced(copy.replace(loaded.named["uni0652"], outline=narrow)), steps=(Step.MARKS,)))
    marks = [after.drawn(name) for name in ("uni064B", "uni06DB", "uni0650", "uni064F", "uni064C", "uni0651", "uni06DF", "uni0670")]
    assert all(mark.outline and mark.advance == 0.0 for mark in marks)
    assert [len(mark.outline.pieces) for mark in marks[:2]] == [2, 3]
    assert _box(after, "uni06DF").height < _box(after, "uni0652").height
    (counter,) = (box for void in after.drawn("uni0652").outline.counters if (box := void.bounds))
    assert counter.width > 20.0


def test_quranic_marks_synthesizes_small_letters_thickens_hairlines_and_composes_iqlab() -> None:
    """The small letters a face lacks are drawn at zero advance from the letters their Unicode names spell, a hairline sign thickens, and a tanwin before the small meem of its side is read as its vowel, above for a fathatan and below for a kasratan."""
    glyphs = {
        "uni0627": (300, ((100, 0, 200, 700),)),
        "uni0633": (500, ((0, 0, 500, 150), (0, 150, 100, 350), (200, 150, 300, 350))),
        "uni0646": (400, ((50, 0, 350, 250),)),
        "uni064E": (0, ((-80, 0, 80, 80),)),
        "uni0650": (0, ((-80, -80, 80, 0),)),
        "uni064B": (0, ((-80, 0, 80, 80), (-80, 120, 80, 200))),
        "uni064D": (0, ((-80, -80, 80, 0), (-80, -200, 80, -120))),
        "uni06E2": (0, ((-50, 0, 50, 100),)),
        "uni06ED": (0, ((-50, -100, 50, 0),)),
        "uni06DD": (500, ((240, 0, 252, 500),)),
    }
    before = settled(imported(OpenTypeFont(data=draw_ttf(glyphs)), NASKH))
    after = settled(drawn(before, steps=(Step.QURANIC_MARKS,)))
    assert all(mark.outline and mark.advance == 0.0 for mark in map(after.drawn, ("uni06DC", "uni06E8")))
    assert after.drawn("uni06DD").outline.area > before.drawn("uni06DD").outline.area
    font = settled(Build.of(after)).font
    assert [font.shaped(f"\u0627{marks}").names[:2] for marks in ("\u064b\u06e2", "\u064d\u06ed", "\u064b\u06ed")] == [("uni06E2", "uni064E"), ("uni06ED", "uni0650"), ("uni06ED", "uni064B")]


# --- [JOINS]


def test_joins_aligns_band_to_baseline_bridges_edges_draws_kashida(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """Joining strokes drawn from 80 to 200 move to the baseline and reach 12 units past each joining edge, `(1 - 2 * sqrt(1 - 0.87)) / 24` em rounded up, and the kashida is that stroke at a quarter em."""
    strokes = {"uni0628": (50, 450), "uni0628.init": (20, 450), "uni0628.medi": (0, 500), "uni0628.fina": (50, 480), "uni0640": (0, 500)}
    reached = {"uni0628": (50, 450), "uni0628.init": (-12, 450), "uni0628.medi": (-12, 512), "uni0628.fina": (50, 512), "uni0640": (-12, 262)}
    source = stepped(NASKH, draw_ttf({name: (500, ((left, 80, right, 200),)) for name, (left, right) in strokes.items()}), Step.JOINS)
    assert {name: source.bounds(name) for name in reached} == {name: Box(left, 0, right, 120) for name, (left, right) in reached.items()}
    assert source.named["uni0640"].advance == 250.0


def test_join_bridge_leaves_a_dot_inside_the_band_apart(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """A final jeem's dot inside the band height near its joining edge stays a dot, the bridge running from the stroke at the edge, as Abnus ExtraBold's `ج` and `ن` keep theirs."""
    glyphs = BEH | {"uni0628.medi": (600, ((0, 0, 600, 150),)), **dict.fromkeys(("uni062C", "uni062C.fina"), (600, ((480, 0, 600, 150), (0, -300, 600, -200), (420, 30, 460, 90))))}
    assert len(stepped(NASKH, draw_ttf(glyphs), Step.JOINS).drawn("uni062C.fina").outline.pieces) == 3


# --- [SIZES]


def test_scale_scales_script_and_non_script_separately_caps_marked_span(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """An alef half an em tall is drawn at 0.7 em while a Latin letter keeps its size, and stays at half an em where a mark over it already fills the greatest line or the face states no height, all on the face's 2048 units per em."""
    glyphs = {"uni0627": (300, ((100, 0, 200, 500),)), "A": (500, ((50, 0, 450, 600),)), "uni064E": (0, ((-50, 1200, 50, 1500),))}
    data = draw_ttf(glyphs, features="markClass uni064E <anchor 0 1200> @TOP; feature mark { pos base uni0627 <anchor 150 1200> mark @TOP; } mark;")
    free, capped, unscaled = (
        stepped(copy.replace(NASKH, proportions=Proportions(alef_height=height, line_height=(1.0, 1.5)), coverage=Coverage(texts=Corpus(marked=marked))), data, Step.SCALE)
        for height, marked in ((0.70, ()), (0.70, ("\u0627\u064e",)), (None, ()))
    )
    assert free.upem == 2048
    heights = (_box(free, "uni0627").ymax, _box(free, "A").ymax, _box(capped, "uni0627").ymax, _box(unscaled, "uni0627").ymax)
    assert heights == pytest.approx((1433.6, 1228.8, 1024.0, 1024.0), abs=2.0)


def test_word_signs_stacks_multi_row_signs_keeps_existing() -> None:
    """The one word of `؋` is set in a row and the blessing `ﷺ` in rows no wider than 1.5 and no taller than 1.6 stem heights, and the `ﷲ` a face draws is left alone."""
    letters = (0x0631, 0x0633, 0x0635, 0x0639, 0x0641, 0x0644, 0x0645, 0x0647, 0x0648, 0x0649, 0x064A, 0x0670)
    glyphs = {**dict.fromkeys((f"uni{code:04X}" for code in letters), (300, ((50, 0, 250, 400),))), "uni0627": (300, ((100, 0, 200, 700),)), "uniFDF2": (300, ((0, 0, 120, 120),)), "space": (200, ())}
    before = settled(imported(OpenTypeFont(data=draw_ttf(glyphs)), NASKH))
    after = settled(drawn(before, steps=(Step.WORD_LIGATURES,)))
    assert "uni060B" in after.named
    rows = _box(after, "uniFDFA")
    assert rows.width <= 1.5 * 700 + 2
    assert rows.height <= 1.6 * 700 + 2
    assert _box(after, after.encoded[0xFDF2]) == _box(before, before.encoded[0xFDF2])


# --- [REFUSALS]


@pytest.mark.parametrize(
    "step, member",
    [
        (Step.MARKS, "outline of uni0627 (marks)"),
        (Step.WORD_LIGATURES, "outline of uni0627 (word_ligatures)"),
        (Step.SCALE, "outline of uni0627 (scale)"),
        (Step.JOINS, "medial forms to read the joining stroke from (joins)"),
    ],
)
def test_rules_refuse_missing_geometry(step: Step, member: str) -> None:
    """A face without an alef or medial forms is refused by the first step that measures one, the fault naming both."""
    source = settled(imported(OpenTypeFont(data=draw_ttf(BEH)), NASKH))
    fault, *_ = refused(drawn(source, steps=(step,)), Reason.ABSENT)
    assert fault.member == member


def test_a_refused_outline_names_its_glyph_and_the_step_that_drew_it() -> None:
    """An outline past what skia-pathops can represent fails the cleanup of its own glyph, whose name and step the fault gives."""
    source = settled(imported(OpenTypeFont(data=draw_ttf(BEH | {"uni062A": (600, ((0, 0, 600, 150),))})), NASKH))
    broken = source.replaced(copy.replace(source.named["uni062A"], outline=Box(0.0, 0.0, 1e39, 150.0).outline))
    faults = refused(drawn(broken, steps=(Step.CLEANUP,)), Reason.FAILED, subject="Probe-Regular cleanup")
    assert ["uni062A" in fault.message for fault in faults] == [True]
