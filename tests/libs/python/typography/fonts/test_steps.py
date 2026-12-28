"""Digits, tails, cleanup, marks, joins, scale, word ligatures and ornaments, each step drawn alone over a probe font."""

from collections.abc import Callable
import copy

import msgspec
import pytest

from rasm.fonts.builds import drawn, Step
from rasm.fonts.corpora import Corpus
from rasm.fonts.faces import Face, OrnamentFace, Proportions
from rasm.fonts.opentype import OpenTypeFont
from rasm.fonts.scripts.languages import Coverage
from rasm.fonts.sources.glyphs import Anchor, Role, Source
from rasm.fonts.sources.importing import imported
from rasm.fonts.sources.lookups import ChainedSubstitution, Substitution
from rasm.fonts.sources.outlines import Box, Outline, Point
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


def test_digits_shares_persian_drawings_restrokes_outlier_scales_zero_and_emits_tnum_pnum(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """Shared decimal values take Persian drawings, stroke outliers move toward median pen, zero scales to `zero * stem.height`, and tabular/proportional alternates wire `tnum`/`pnum`."""
    glyphs = {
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
    face = copy.replace(NASKH, proportions=Proportions(zero_width=0.30))
    data = draw_ttf(glyphs)
    before = settled(imported(OpenTypeFont(data=data), face))
    after = stepped(face, data, Step.DIGITS)

    assert after.drawn("uni0661").outline.area == pytest.approx(after.drawn("uni06F1").outline.area, rel=1e-3)
    assert after.drawn("uni0664").outline.area != pytest.approx(after.drawn("uni06F4").outline.area, rel=1e-2)

    stroke_before, stroke_after = (2 * outline.area / outline.perimeter for outline in (source.drawn("uni06F2").outline for source in (before, after)))
    assert stroke_after > stroke_before * 2.0

    assert _box(after, "uni06F0").width == pytest.approx(210.0, abs=2.0)

    digit_names = tuple(name for name in glyphs if name != "uni0627")
    assert len({round(after.named[name].advance, 2) for name in digit_names}) == 1
    alternates = {name: f"{name}.pnum" for name in digit_names}
    assert after.named.keys() >= set(alternates.values())
    singles = {(tag, left, right) for lookup in after.lookups if isinstance(lookup, Substitution) for tag in lookup.features for (left,), (right,) in lookup.rules.items()}
    assert singles >= {entry for left, right in alternates.items() for entry in (("pnum", left, right), ("tnum", right, left))}


def test_digits_proportional_mode_prunes_stale_digit_mappings_and_keeps_other_features(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """Proportional default mode sets distinct widths with uniform `.tnum` alternates and preserves unrelated feature tags sharing a prior lookup."""
    glyphs = {
        "uni0627": (300, ((100, 0, 200, 700),)),
        "uni06F1": (500, ((200, 0, 280, 600),)),
        "uni06F3": (600, ((50, 0, 550, 120), (50, 0, 170, 600))),
        "uni06F1.old": (500, ((200, 0, 280, 600),)),
        "A": (500, ((50, 0, 450, 600),)),
        "B": (500, ((50, 0, 450, 600),)),
    }
    features = "lookup shared { sub uni06F1 by uni06F1.old; sub A by B; } shared;\nfeature tnum { lookup shared; } tnum;\nfeature ss01 { lookup shared; } ss01;"
    face = copy.replace(NASKH, proportions=Proportions(proportional_digits=True))
    after = stepped(face, draw_ttf(glyphs, features=features), Step.DIGITS)

    assert after.named["uni06F1"].advance < after.named["uni06F3"].advance
    assert after.named["uni06F1.tnum"].advance == pytest.approx(after.named["uni06F3.tnum"].advance)
    assert any(isinstance(lookup, Substitution) and "ss01" in lookup.features and lookup.rules.get(("A",)) == ("B",) for lookup in after.lookups)
    assert {lookup.rules["uni06F1",] for lookup in after.lookups if isinstance(lookup, Substitution) and "tnum" in lookup.features and ("uni06F1",) in lookup.rules} == {("uni06F1.tnum",)}


def test_tails_compresses_long_final_tail_shifts_dots_and_anchors_and_skips_short_or_initial() -> None:
    """`Tails` shortens only final/isolated tail-group letters past `length * stem.height`, shifting dots and anchors proportionally while leaving short, initial, and non-tail glyphs unchanged."""
    glyphs = {
        "uni0627": (300, ((100, 0, 200, 700),)),
        "uni0627.fina": (1200, ((0, 0, 1200, 120),)),
        "uni0628": (500, ((0, 0, 500, 120), (210, -200, 280, -130))),
        "uni0628.init": (1200, ((0, 0, 1200, 120), (500, -200, 570, -130))),
        "uni0628.fina": (1200, ((0, 0, 1200, 120), (1080, 120, 1200, 300), (500, -200, 570, -130))),
    }
    face = copy.replace(NASKH, proportions=Proportions(tail_length=1.0))
    original = OpenTypeFont(data=draw_ttf(glyphs))
    loaded = settled(imported(original, face))
    anchored = loaded.replaced(msgspec.structs.replace(loaded.named["uni0628.fina"], anchors=(Anchor(name="top", x=600.0, y=350.0),)))
    after = settled(drawn(anchored, steps=(Step.TAILS,)))

    cut = _box(anchored, "uni0628.fina").width - _box(after, "uni0628.fina").width
    assert cut > 100.0
    assert after.named["uni0628.fina"].advance == pytest.approx(1200.0 - cut, abs=1.0)
    assert len(after.drawn("uni0628.fina").outline.pieces) == 2
    (anchor_after,) = after.named["uni0628.fina"].anchor("top").to_list()
    assert anchor_after.x < 600.0
    untouched = ("uni0628", "uni0628.init", "uni0627.fina")
    assert tuple(map(after.bounds, untouched)) == tuple(map(anchored.bounds, untouched))


@pytest.mark.parametrize(
    "name, dots, expected_count, elongation",
    [
        pytest.param("uni06CC", ((150, -220, 210, -160), (290, -220, 350, -160)), 3, 1.0, id="narrow-dots-not-spurs"),
        pytest.param("uni062A", ((190, 250, 310, 300),), 2, 2.4, id="two-dot-dash-not-round"),
        pytest.param("uni062B", ((180, 250, 240, 310), (250, 250, 310, 310)), 3, 1.0, id="redrawn-dots-apart"),
    ],
)
def test_cleanup_keeps_a_letters_dots_apart_and_in_shape(
    stepped: Callable[[Face, bytes, Step], Source],
    outers: Callable[[Source, str], tuple[tuple[float, float], ...]],
    name: str,
    dots: tuple[tuple[int, int, int, int], ...],
    expected_count: int,
    elongation: float,
) -> None:
    """Narrow dots survive spur-cutting, enlarged dots remain separate, and a two-dot dash retains its shape."""
    body = (0, 0, 500, 150)
    source = stepped(NASKH, draw_ttf(BEH | {name: (500, (body,)), f"{name}.medi": (500, (body, *dots))}), Step.CLEANUP)
    measured = outers(source, f"{name}.medi")
    assert len(measured) == expected_count
    assert measured[0][1] == pytest.approx(elongation, rel=0.02)


def test_floor_holds_each_side_of_a_letter_apart(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """A flourish drawn 10 units over a beh's body rises off it while the dot under the body stays at -200, as Shabtab's crescent and star do, never dragged through the body as one group."""
    glyphs = BEH | {"uni0628.medi": (600, ((0, 0, 600, 150), (200, 160, 400, 200), (265, -200, 335, -130)))}
    pieces = stepped(NASKH, draw_ttf(glyphs), Step.CLEANUP).drawn("uni0628.medi").outline.pieces
    dot, body, flourish = sorted((box for piece in pieces if (box := piece.bounds)), key=lambda box: box.ymin)
    assert (dot.ymin, body.ymin, body.ymax) == (pytest.approx(-200, abs=1), 0, 150)
    assert flourish.ymin > 160
    assert flourish.height == pytest.approx(40, abs=1)


def test_join_bridge_leaves_a_dot_inside_the_band_apart(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """A final jeem's dot inside the band height near its joining edge stays a dot, the bridge running from the stroke at the edge, as Abnus ExtraBold's `ج` and `ن` keep theirs."""
    glyphs = BEH | {"uni0628.medi": (600, ((0, 0, 600, 150),)), **dict.fromkeys(("uni062C", "uni062C.fina"), (600, ((480, 0, 600, 150), (0, -300, 600, -200), (420, 30, 460, 90))))}
    assert len(stepped(NASKH, draw_ttf(glyphs), Step.JOINS).drawn("uni062C.fina").outline.pieces) == 3


def test_cleanup_snaps_straight_art_drops_slivers_and_opens_narrow_counters(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """Points of straight art within the snap distance share a coordinate, a piece thinner than the sliver stroke goes, and a counter narrower than the counter width opens to it."""

    def face(proportions: Proportions, /) -> Face:
        return copy.replace(NASKH, proportions=proportions)

    slivered = draw_ttf({"uni0628": (600, ((0, 0, 600, 150), (100, 250, 102, 260)))})
    assert len(stepped(face(Proportions(sliver=0.005)), slivered, Step.CLEANUP).drawn("uni0628").outline.pieces) == 1

    jittered = draw_ttf({"uni0628": (600, (((0, 0), (600, 3), (597, 150), (2, 148)),))})
    points = tuple(*contour for contour in stepped(face(Proportions(snap=0.01)), jittered, Step.CLEANUP).drawn("uni0628").outline.contours)
    assert (len({round(point.x, 3) for point in points}), len({round(point.y, 3) for point in points})) == (2, 2)

    ring = (((0, 0), (400, 0), (400, 400), (0, 400)), ((180, 180), (180, 220), (220, 220), (220, 180)))
    (counter,) = stepped(face(Proportions(counter_width=0.08)), draw_ttf(BEH | {"uni0645": (500, ring)}), Step.CLEANUP).drawn("uni0645").outline.counters
    assert counter.bounds is not None
    assert counter.bounds.width == pytest.approx(80.0, abs=1.5)


def test_marks_draw_each_missing_shape_and_open_a_narrow_sukun() -> None:
    """The marks step draws a mark of every shape the face lacks from its own letters, small ones smaller, and widens the counter of a sukun drawn nearly closed."""
    glyphs = {
        "uni0627": (300, ((100, 0, 200, 700),)),
        "uni0628": (600, ((0, 0, 600, 150), (265, -200, 335, -130))),
        "uni0648": (400, ((100, 100, 300, 350),)),
        "uni0633": (600, ((0, 0, 600, 200),)),
        "uni0633.medi": (600, ((0, 0, 600, 120), (50, 120, 150, 300), (250, 120, 350, 300), (450, 120, 550, 300))),
        "uni064E": (0, ((-80, 0, 80, 60),)),
        "uni0652": (0, ((-100, 0, 100, 200),)),
    }
    face = copy.replace(NASKH, proportions=Proportions(sukun_counter=0.5))
    original = OpenTypeFont(data=draw_ttf(glyphs))
    loaded = settled(imported(original, face))
    narrow_ring = Outline((
        (Point(x=-100.0, y=0.0), Point(x=100.0, y=0.0), Point(x=100.0, y=200.0), Point(x=-100.0, y=200.0)),
        (Point(x=-10.0, y=90.0), Point(x=-10.0, y=110.0), Point(x=10.0, y=110.0), Point(x=10.0, y=90.0)),
    ))
    seeded = loaded.replaced(msgspec.structs.replace(loaded.named["uni0652"], outline=narrow_ring))
    after = settled(drawn(seeded, steps=(Step.MARKS,)))

    synthesized = ("uni0650", "uni064B", "uni064F", "uni064C", "uni0651", "uni06DF", "uni0670", "uni06DB")
    assert all(name in after.named and after.named[name].advance == 0.0 and after.drawn(name).outline for name in synthesized)
    assert len(after.drawn("uni064B").outline.pieces) == 2
    assert len(after.drawn("uni06DB").outline.pieces) == 3
    assert _box(after, "uni06DF").height < _box(after, "uni0652").height

    (counter,) = after.drawn("uni0652").outline.counters
    assert counter.bounds is not None
    assert counter.bounds.width > 20.0


def test_quranic_marks_synthesizes_small_letters_thickens_hairlines_and_composes_iqlab() -> None:
    """Small letter marks are drawn from the letters their Unicode names spell, a hairline sign thickens, and a tanwin before the iqlab meem of its own side reduces to its vowel."""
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
    original = OpenTypeFont(data=draw_ttf(glyphs))
    before = settled(imported(original, NASKH))
    after = settled(drawn(before, steps=(Step.QURANIC_MARKS,)))

    assert all(name in after.named and after.named[name].advance == 0.0 and after.drawn(name).outline for name in ("uni06DC", "uni06E8"))
    assert after.drawn("uni06DD").outline.area > before.drawn("uni06DD").outline.area

    ccmp = next(lookup for lookup in after.lookups if isinstance(lookup, ChainedSubstitution) and "ccmp" in lookup.features)
    pairs = {(chain.input[0][0], chain.lookahead[0], *single.rules.items()) for chain in ccmp.rules for single in chain.input[0][1]}
    assert pairs == {((mark,), (meem,), ((mark,), (vowel,))) for mark, meem, vowel in (("uni064B", "uni06E2", "uni064E"), ("uni064D", "uni06ED", "uni0650"))}


def test_word_ligatures_stack_rows_within_their_size_and_keep_drawn_ones() -> None:
    """A word ligature of several words is set in rows no wider than 1.5 and no taller than 1.6 stem heights, one of a single word in a row, and one the face draws stays."""
    rect = ((50, 0, 250, 400),)
    codes = (0x0627, 0x0631, 0x0633, 0x0635, 0x0639, 0x0641, 0x0644, 0x0645, 0x0647, 0x0648, 0x0649, 0x064A, 0x0670, 0xFDF2)
    glyphs = {**dict.fromkeys((f"uni{code:04X}" for code in codes), (300, rect)), "uni0627": (300, ((100, 0, 200, 700),)), "uniFDF2": (300, ((0, 0, 120, 120),)), "space": (200, ())}
    original = OpenTypeFont(data=draw_ttf(glyphs))
    before = settled(imported(original, NASKH))
    after = settled(drawn(before, steps=(Step.WORD_LIGATURES,)))

    assert "uni060B" in after.named
    assert "uniFDFA" in after.named
    multi = _box(after, "uniFDFA")
    assert multi.width <= 1.5 * 700 + 2
    assert multi.height <= 1.6 * 700 + 2
    assert _box(after, after.encoded[0xFDF2]) == _box(before, before.encoded[0xFDF2])


def test_joins_sit_on_the_baseline_and_reach_into_their_neighbors(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """Joining strokes drawn from 80 to 200 move to the baseline and reach 12 units past each joining edge, `(1 - 2 * sqrt(1 - 0.87)) / 24` em rounded up, and the kashida is that stroke at a quarter em."""
    glyphs = {
        "uni0628": (500, ((50, 80, 450, 200),)),
        "uni0628.init": (500, ((20, 80, 450, 200),)),
        "uni0628.medi": (500, ((0, 80, 500, 200),)),
        "uni0628.fina": (500, ((50, 80, 480, 200),)),
        "uni0640": (300, ((0, 80, 300, 200),)),
    }
    after = stepped(NASKH, draw_ttf(glyphs), Step.JOINS)
    assert _box(after, "uni0628.medi") == Box(-12.0, 0.0, 512.0, 120.0)
    assert _box(after, "uni0628.init").xmin == pytest.approx(-12.0)
    assert _box(after, "uni0628.fina").xmax == pytest.approx(512.0)
    assert (_box(after, "uni0640"), after.named["uni0640"].advance) == (Box(-12.0, 0.0, 262.0, 120.0), 250.0)


def test_scale_sets_the_alef_height_within_the_line_and_leaves_other_scripts_their_size(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """An alef 500 of 1000 units tall is drawn 0.7 em tall while a Latin letter keeps its size, less where marked text would pass the greatest line pitch, and keeps its size where the face states no height."""
    data = draw_ttf({"uni0627": (300, ((100, 0, 200, 500),)), "A": (500, ((50, 0, 450, 600),)), "uni064E": (0, ((-50, 1200, 50, 1500),))})

    def scaled(height: float | None, /, *marked: str) -> Source:
        return stepped(copy.replace(NASKH, proportions=Proportions(alef_height=height, line_height=(1.0, 1.5)), coverage=Coverage(texts=Corpus(marked=marked))), data, Step.SCALE)

    free, capped, kept = scaled(0.70), scaled(0.70, "\u0627\u064e"), scaled(None)
    assert free.upem == 2048
    assert (_box(free, "uni0627").ymax, _box(free, "A").ymax) == pytest.approx((0.70 * 2048, 0.6 * 2048), abs=2.0)
    assert _box(capped, "uni0627").ymax < _box(free, "uni0627").ymax
    assert _box(kept, "uni0627").ymax == pytest.approx(0.5 * 2048, abs=2.0)


def test_ornaments_deduplicates_shapes_keeps_tiles_drops_text_and_adds_nbsp(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """`Ornaments` drops text-encoded glyphs, merges near-identical shapes retaining existing PUA codes, centers non-tiles, preserves overlapping tiles' advance, and sets space + NBSP."""
    glyphs = {
        "space": (300, ()),
        "A": (500, ((50, 0, 450, 600),)),
        "dup_unencoded": (400, ((0, 0, 200, 200),)),
        "dup_pua": (400, ((50, 50, 250, 250),)),
        "distinct_bar": (400, ((20, 0, 320, 100),)),
        "tile": (400, ((-20, 0, 420, 400),)),
    }
    cmap = {0x0020: "space", 0x0041: "A", 0xE050: "dup_pua"}
    face = OrnamentFace(family="Flora", style="Regular", first=0xE100)
    after = stepped(face, draw_ttf(glyphs, cmap=cmap), Step.ORNAMENTS)

    assert 0x0041 not in after.encoded
    assert after.encoded[0x0020] == "space"
    assert after.encoded[0x00A0] == "space"
    assert after.named["space"].advance == pytest.approx(0.217 * 1000)

    ornaments = after.by_role(Role.ORNAMENT)
    assert len(ornaments) == 3
    assert {0xE050, 0xE100, 0xE101} == {code for glyph in ornaments for code in glyph.codes}
    tile = next(glyph for glyph in ornaments if (box := after.bounds(glyph.name.text)) is not None and box.xmin < 0)
    assert tile.advance == 400.0
    assert after.bounds(tile.name.text) == Box(-20.0, 0.0, 420.0, 400.0)


@pytest.mark.parametrize(
    "step, member",
    [
        (Step.MARKS, "outline of uni0627 (marks)"),
        (Step.WORD_LIGATURES, "outline of uni0627 (word_ligatures)"),
        (Step.SCALE, "outline of uni0627 (scale)"),
        (Step.JOINS, "medial forms to read the joining stroke from (joins)"),
    ],
)
def test_a_step_names_the_glyph_it_measures_and_a_source_lacks(step: Step, member: str) -> None:
    """A face without an alef or medial forms is refused by the first step that measures one, the fault naming both."""
    original = OpenTypeFont(data=draw_ttf({"uni0628": (500, ((0, 0, 500, 150),))}))
    faults = refused(drawn(settled(imported(original, NASKH)), steps=(step,)), Reason.ABSENT)
    assert faults[0].member == member


def test_a_refused_outline_names_its_glyph_and_the_step_that_drew_it() -> None:
    """An outline past what skia-pathops can represent fails the cleanup of its own glyph, whose name and step the fault gives."""
    source = settled(imported(OpenTypeFont(data=draw_ttf(BEH | {"uni062A": (600, ((0, 0, 600, 150),))})), NASKH))
    broken = source.replaced(copy.replace(source.named["uni062A"], outline=Box(0.0, 0.0, 1e39, 150.0).outline))
    (fault,) = refused(drawn(broken, steps=(Step.CLEANUP,)), Reason.FAILED, subject="Probe-Regular cleanup")
    assert "uni062A" in fault.message
