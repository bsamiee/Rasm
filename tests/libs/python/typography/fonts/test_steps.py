"""Digits, tails, cleanup, marks, joins, scale and word ligatures, each step drawn alone over a probe font."""

from collections.abc import Callable
import copy

import pytest

from rasm.fonts.builds import Build, drawn, Step
from rasm.fonts.corpora import Corpus
from rasm.fonts.faces import Face, Proportions
from rasm.fonts.opentype import OpenTypeFont
from rasm.fonts.scripts.languages import Coverage
from rasm.fonts.sources.glyphs import Source
from rasm.fonts.sources.importing import imported
from rasm.fonts.sources.outlines import Box
from rasm.records.faults import Reason
from rasm.testing.fonts import draw_ttf
from rasm.testing.outcomes import refused, settled

# --- [VALUES] ---------------------------------------------------------------------------

NASKH = Face(family="Probe", style="Regular", coverage=Coverage(texts=Corpus(prose=frozendict(fa=()))))
BEH = {"uni0628": (600, ((0, 0, 600, 150), (265, -200, 335, -130)))}

# --- [OPERATIONS] -----------------------------------------------------------------------


def _box(source: Source, name: str, /) -> Box:
    box = source.bounds(name)
    assert box is not None, name
    return box


# --- [TESTS] ----------------------------------------------------------------------------

# --- [LETTERS]


@pytest.mark.parametrize("proportional", [False, True])
def test_digits_keep_one_width_under_tnum_and_their_own_under_pnum(stepped: Callable[[Face, bytes, Step], Source], *, proportional: bool) -> None:
    """Either kind is the default a face asks for, and both are reached from it, past the `tnum` of the original, whose `ss01` stays. An Arabic one is the Persian one, and the four the two languages draw apart keeps its own form."""
    glyphs = {
        "uni0627": (300, ((100, 0, 200, 700),)),
        **dict.fromkeys(("uni06F1", "uni06F1.old"), (500, ((200, 0, 280, 600),))),
        "uni06F3": (600, ((50, 0, 550, 120), (50, 0, 170, 600))),
        "uni06F4": (500, ((100, 0, 220, 600), (100, 300, 420, 420))),
        "uni0661": (500, ((50, 0, 450, 600),)),
        "uni0664": (500, ((100, 0, 400, 120), (280, 0, 400, 600))),
        **dict.fromkeys("AB", (500, ((50, 0, 450, 600),))),
    }
    features = "lookup shared { sub uni06F1 by uni06F1.old; sub A by B; } shared;\nfeature tnum { lookup shared; } tnum;\nfeature ss01 { lookup shared; } ss01;"
    face = copy.replace(NASKH, proportions=Proportions(proportional_digits=proportional))
    font = settled(Build.of(stepped(face, draw_ttf(glyphs, features=features), Step.DIGITS))).font
    tabular, own, default = ({font.shaped(digit, features=dict.fromkeys(tags, 1)).width for digit in "۱۳"} for tags in (("tnum",), ("pnum",), ()))
    assert (len(tabular), len(own), default) == (1, 2, own if proportional else tabular)
    assert font.shaped("A", features={"ss01": True}).names == ("B",)
    one, four = (font.outline(font.encoded[arabic]).overlap(font.outline(font.encoded[persian])) for arabic, persian in ((0x0661, 0x06F1), (0x0664, 0x06F4)))
    assert one > 0.99 > four


def test_a_long_final_tail_is_shortened_with_its_advance(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """A final beh 1200 units wide is drawn at the one stem height the face asks for, its dot apart, and one that joins the letter after it stays as drawn."""
    glyphs = BEH | {
        "uni0627": (300, ((100, 0, 200, 700),)),
        "uni0628.init": (1200, ((0, 0, 1200, 120), (500, -200, 570, -130))),
        "uni0628.fina": (1200, ((0, 0, 1200, 120), (1080, 120, 1200, 300), (500, -200, 570, -130))),
    }
    source = stepped(copy.replace(NASKH, proportions=Proportions(tail_length=1.0)), draw_ttf(glyphs), Step.TAILS)
    assert (_box(source, "uni0628.fina").width, source.named["uni0628.fina"].advance) == pytest.approx((700.0, 700.0), abs=1.0)
    assert len(source.drawn("uni0628.fina").outline.pieces) == 2
    assert _box(source, "uni0628.init").width == 1200.0


# --- [CLEANUP]


@pytest.mark.parametrize(
    "name, dots, expected_count, elongation",
    [
        pytest.param("uni06CC", ((150, -220, 210, -160), (290, -220, 350, -160)), 3, 1.0, id="narrow-dots-not-spurs"),
        pytest.param("uni062A", ((190, 250, 310, 300),), 2, 2.4, id="two-dot-dash-not-round"),
        pytest.param("uni062B", ((180, 250, 240, 310), (250, 250, 310, 310)), 3, 1.0, id="redrawn-dots-apart"),
    ],
)
def test_cleanup_keeps_a_letters_dots_apart_and_in_shape(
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
    assert (dot.ymin, body.ymin, body.ymax, flourish.height) == pytest.approx((-200, 0, 150, 40), abs=1)
    assert flourish.ymin > 160


def test_a_narrow_counter_opens_to_the_width_the_face_asks_for(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """The counter of a meem 40 units wide is drawn 80 wide at 0.08 em, wide enough to stay open in small text."""
    ring = (((0, 0), (400, 0), (400, 400), (0, 400)), ((180, 180), (180, 220), (220, 220), (220, 180)))
    source = stepped(copy.replace(NASKH, proportions=Proportions(counter_width=0.08)), draw_ttf(BEH | {"uni0645": (500, ring)}), Step.CLEANUP)
    (counter,) = source.drawn("uni0645").outline.counters
    assert 2 * counter.inradius == pytest.approx(80.0, abs=1.5)


# --- [MARKS]


def test_the_marks_a_face_lacks_are_drawn_from_its_letters(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """A face with a fatha alone gets a mark of every other shape, at no advance, the tanwin in two strokes and the sign of three dots in three."""
    glyphs = BEH | {
        "uni0627": (300, ((100, 0, 200, 700),)),
        "uni0648": (400, ((100, 100, 300, 350),)),
        "uni0633.medi": (600, ((0, 0, 600, 120), (50, 120, 150, 300), (250, 120, 350, 300), (450, 120, 550, 300))),
        "uni0633": (600, ((0, 0, 600, 200),)),
        "uni064E": (0, ((-80, 0, 80, 60),)),
    }
    source = stepped(NASKH, draw_ttf(glyphs), Step.MARKS)
    marks = [source.drawn(name) for name in ("uni064B", "uni06DB", "uni0650", "uni064F", "uni064C", "uni0651", "uni0652", "uni0670")]
    assert all(mark.outline and mark.advance == 0.0 for mark in marks)
    assert [len(mark.outline.pieces) for mark in marks[:2]] == [2, 3]


def test_a_tanwin_before_the_small_meem_of_its_side_is_read_as_its_vowel(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """Quranic text writes iqlab as a vowel and a small meem, above for a fathatan and below for a kasratan, and the small letters a face lacks are drawn from the letters their Unicode names spell."""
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
    }
    source = stepped(NASKH, draw_ttf(glyphs), Step.QURANIC_MARKS)
    font = settled(Build.of(source)).font
    assert all(source.drawn(name).outline for name in ("uni06DC", "uni06E8"))
    assert [font.shaped(f"\u0627{marks}").names[:2] for marks in ("\u064b\u06e2", "\u064d\u06ed", "\u064b\u06ed")] == [("uni06E2", "uni064E"), ("uni06ED", "uni0650"), ("uni06ED", "uni064B")]


# --- [JOINS]


def test_joins_sit_on_the_baseline_and_reach_into_their_neighbors(stepped: Callable[[Face, bytes, Step], Source]) -> None:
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


def test_scale_sets_the_alef_height_within_the_line_and_leaves_other_scripts_their_size(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """An alef half an em tall is drawn at 0.7 em while a Latin letter keeps its size, and stays at half an em where a mark over it already fills the greatest line."""
    glyphs = {"uni0627": (300, ((100, 0, 200, 500),)), "A": (500, ((50, 0, 450, 600),)), "uni064E": (0, ((-50, 1200, 50, 1500),))}
    data = draw_ttf(glyphs, features="markClass uni064E <anchor 0 1200> @TOP; feature mark { pos base uni0627 <anchor 150 1200> mark @TOP; } mark;")
    free, capped = (
        stepped(copy.replace(NASKH, proportions=Proportions(alef_height=0.70, line_height=(1.0, 1.5)), coverage=Coverage(texts=Corpus(marked=marked))), data, Step.SCALE)
        for marked in ((), ("\u0627\u064e",))
    )
    heights = (_box(free, "uni0627").ymax, _box(free, "A").ymax, _box(capped, "uni0627").ymax)
    assert tuple(height / free.upem for height in heights) == pytest.approx((0.7, 0.6, 0.5), abs=1e-3)


def test_a_word_ligature_of_several_rows_keeps_its_size_and_a_drawn_one_stays() -> None:
    """The blessing `ﷺ` is set in rows no wider than 1.5 and no taller than 1.6 stem heights, and the `ﷲ` a face draws is left alone."""
    letters = (0x0631, 0x0633, 0x0635, 0x0639, 0x0641, 0x0644, 0x0645, 0x0647, 0x0648, 0x0649, 0x064A, 0x0670)
    glyphs = {**dict.fromkeys((f"uni{code:04X}" for code in letters), (300, ((50, 0, 250, 400),))), "uni0627": (300, ((100, 0, 200, 700),)), "uniFDF2": (300, ((0, 0, 120, 120),)), "space": (200, ())}
    before = settled(imported(OpenTypeFont(data=draw_ttf(glyphs)), NASKH))
    after = settled(drawn(before, steps=(Step.WORD_LIGATURES,)))
    rows = _box(after, "uniFDFA")
    assert rows.width <= 1.5 * 700 + 2
    assert rows.height <= 1.6 * 700 + 2
    assert _box(after, after.encoded[0xFDF2]) == _box(before, before.encoded[0xFDF2])


# --- [REFUSALS]


@pytest.mark.parametrize("step, member", [(Step.SCALE, "outline of uni0627 (scale)"), (Step.JOINS, "medial forms to read the joining stroke from (joins)")])
def test_a_step_names_what_it_measures_and_a_source_lacks(step: Step, member: str) -> None:
    """A face without an alef or medial forms is refused by the first step that measures one, the fault naming both."""
    source = settled(imported(OpenTypeFont(data=draw_ttf(BEH)), NASKH))
    fault, *_ = refused(drawn(source, steps=(step,)), Reason.ABSENT)
    assert fault.member == member


def test_a_refused_outline_names_its_glyph_and_the_step_that_drew_it() -> None:
    """An outline past what skia-pathops can represent fails the cleanup of its own glyph, whose name and step the fault gives."""
    source = settled(imported(OpenTypeFont(data=draw_ttf(BEH | {"uni062A": (600, ((0, 0, 600, 150),))})), NASKH))
    broken = source.replaced(copy.replace(source.named["uni062A"], outline=Box(0.0, 0.0, 1e39, 150.0).outline))
    (fault,) = refused(drawn(broken, steps=(Step.CLEANUP,)), Reason.FAILED, subject="Probe-Regular cleanup")
    assert "uni062A" in fault.message
