"""Anchors and the lookups that move dots and marks: a hamza moved off its neighbor, a kasra dropped under a tail, marks seated under the baseline, and dots kept near their seat."""

from collections.abc import Callable
import functools

from fontTools.otlLib.builder import LOOKUP_FLAG_IGNORE_MARKS
import msgspec
import pytest

from rasm.testing.fonts import draw_ttf, probe_font
from rasm.testing.outcomes import settled
from rasm.typography.builds import drawn, Step
from rasm.typography.compiled import CompiledFont
from rasm.typography.corpora import Corpus
from rasm.typography.faces import Face
from rasm.typography.sources.glyphs import Component, Source
from rasm.typography.sources.importing import imported
from rasm.typography.sources.lookups import ChainedAdjustment, ChainedSubstitution, SingleSubstitution
from rasm.typography.sources.outlines import Outline

# --- [VALUES] ---------------------------------------------------------------------------

NASKH = Face(family="Probe", style="Regular")

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="module")
def anchoring(corpus: Corpus) -> Callable[[], Source]:
    """Returns the anchor step over a fresh copy of an imported probe of the script's required letters, run once so every cache is warm before memray traces."""
    script = NASKH.script
    data, _, _ = probe_font(22, with_features=True, required=(script.stem, script.head, script.teeth, script.dotted))
    source = settled(imported(CompiledFont(data=data), NASKH))

    def applied() -> Source:
        return settled(drawn(msgspec.structs.replace(source), CompiledFont(data=data), corpus=corpus, steps=(Step.ANCHORS,)))

    applied()
    return applied


# --- [TESTS] ----------------------------------------------------------------------------


def test_anchors_move_a_hamza_off_its_neighbour_and_drop_a_kasra_under_a_tail(stepped: functools.partial[Source]) -> None:
    """The hamza of `ئ` touching the alef after it moves to a `calt` alternate matched across marks, and a kasra over a yeh's returning tail drops below it."""
    glyphs = {
        "uni0627": (300, ((100, 0, 200, 700),)),
        "uni0627.fina": (300, ((100, 0, 300, 700),)),
        "uni0628": (600, ((0, 0, 600, 150), (265, -200, 335, -130))),
        "uni0628.init": (600, ((0, 0, 600, 150), (265, -200, 335, -130))),
        "uni0626": (500, ((0, 0, 500, 150), (200, 250, 300, 330))),
        "uni0626.init": (400, ((0, 0, 400, 150), (5, 250, 105, 330))),
        "uni064A": (500, ((0, 0, 500, 150),)),
        "uni064A.fina": (500, ((0, 0, 500, 150), (500, -300, 1000, -200))),
        "uni0650": (0, ((-60, -40, 60, 0),)),
    }
    source = stepped(NASKH, draw_ttf(glyphs), Step.ANCHORS)
    dots = next(lookup for lookup in source.lookups if isinstance(lookup, ChainedSubstitution))
    moved = next(
        single.mapping["uni0626.init"]
        for chain in dots.rules
        for names, applied in chain.input
        if names == ("uni0626.init",) and chain.lookahead == (("uni0627.fina",),)
        for single in applied
        if isinstance(single, SingleSubstitution)
    )
    assert dots.flags & LOOKUP_FLAG_IGNORE_MARKS
    assert source.drawn(moved).outline != source.drawn("uni0626.init").outline
    drops = next(lookup for lookup in source.lookups if isinstance(lookup, ChainedAdjustment) and lookup.mark_filtering == frozenset({"uni0650"}))
    assert any(
        "uni0628.init" in chain.input[0][0] and chain.lookahead and "uni064A.fina" in chain.lookahead[0] and (adjustment := chain.input[1][1]) is not None and adjustment.y_placement < 0
        for chain in drops.rules
    )


def test_anchors_seat_a_below_mark_under_the_baseline_of_a_raised_letter(stepped: functools.partial[Source]) -> None:
    """An isolated hamza drawn over the baseline takes its kasratan under the baseline, where every other letter takes it."""
    glyphs = {"uni0627": (300, ((100, 0, 200, 700),)), "uni0621": (400, ((100, 150, 300, 350),)), "uni064D": (0, ((-60, -80, 60, 0),))}
    source = stepped(NASKH, draw_ttf(glyphs), Step.ANCHORS)
    assert [anchor.y <= 0 for anchor in source.named["uni0621"].anchors if anchor.name.startswith("bottom")] == [True, True]


def test_anchors_move_a_dot_group_no_further_than_its_height(stepped: functools.partial[Source]) -> None:
    """A dash under a final beh beside a stroke descending far below it keeps its seat, where clearing the stroke vertically would drop it under the stroke's foot."""
    glyphs = {
        "uni0627": (300, ((100, 0, 200, 700),)),
        "uni0628": (600, ((0, 0, 600, 150), (250, -300, 350, -200))),
        "uni0628.init": (600, ((0, 0, 600, 150), (0, -600, 10, 150))),
        "uni0628.fina": (600, ((0, 0, 600, 150), (0, -200, 590, -170))),
    }
    source = stepped(NASKH, draw_ttf(glyphs), Step.ANCHORS)
    lowest = [box.ymin for glyph in source.glyphs if glyph.name.text.startswith("uni0628.fina") if (box := source.bounds(glyph.name.text))]
    assert min(lowest) >= -200 - 30


def test_anchors_separate_wide_marks_place_ligature_arms_and_propagate_components(corpus: Corpus, stepped: functools.partial[Source]) -> None:
    """Marks wider than the vowel tier attach to `_topwide`, two-arm ligatures place right-to-left component anchors with `caret_1` between their arms, and a composite mark snaps onto its base anchor."""
    glyphs = {
        "uni0627": (300, ((100, 0, 200, 700),)),
        "uni0644": (300, ((100, 0, 200, 700),)),
        "uni0644_uni0627": (700, ((50, 0, 650, 120), (100, 0, 180, 700), (500, 0, 580, 700))),
        "uni064E": (0, ((-40, 0, 40, 40),)),
        "uni0653": (0, ((-150, 0, 150, 40),)),
        "uni0622": (300, ((100, 0, 200, 700),)),
    }
    data = draw_ttf(glyphs, features="feature rlig { sub uni0644 uni0627 by uni0644_uni0627; } rlig;")
    source = stepped(NASKH, data, Step.ANCHORS)
    assert source.named["uni064E"].anchor("_top").is_some()
    assert source.named["uni0653"].anchor("_topwide").is_some()

    liga = source.named["uni0644_uni0627"]
    (top1,), (top2,), (caret,) = (liga.anchor(name).to_list() for name in ("top_1", "top_2", "caret_1"))
    assert top1.x > caret.x > top2.x
    assert (top1.x, top2.x, caret.x) == (540.0, 140.0, 340.0)

    composite = source.replaced(msgspec.structs.replace(source.named["uni0622"], outline=Outline(), components=(Component(name="uni0627"), Component(name="uni064E")), anchors=()))
    anchored = settled(drawn(composite, CompiledFont(data=data), corpus=corpus, steps=(Step.ANCHORS,)))
    _, mark_part = anchored.named["uni0622"].components
    assert (mark_part.transform[4], mark_part.transform[5]) == (150.0, 700.0)
    assert anchored.named["uni0622"].anchor("top").is_some()


@pytest.mark.limit_memory("32 MB")
def test_repeated_anchoring_is_deterministic_within_memory_budget(anchoring: Callable[[], Source]) -> None:
    """Repeated anchor passes preserve the output within the peak memory budget."""
    expected = anchoring()
    assert all(anchoring() == expected for _ in range(10))
