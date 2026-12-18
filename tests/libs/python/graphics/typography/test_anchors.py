"""Mark anchors and dot alternates of the `Anchors` rebuild: a hamza moved off its neighbour, a kasra dropped under a tail, below marks under the baseline, and dot groups kept near their seat."""

from collections.abc import Callable
import functools

from fontTools.otlLib.builder import LOOKUP_FLAG_IGNORE_MARKS
import msgspec
import pytest

from rasm.testing import settled
from rasm.testing.bench import fixture_cache_filter
from rasm.testing.fonts import draw_ttf, probe_font
from rasm.typography.faces.declaration import Face, TextNaskh
from rasm.typography.faces.glyphs import Component, Joining, Source
from rasm.typography.faces.layout import Contextual, Lifts, Single
from rasm.typography.faces.importing import imported
from rasm.typography.rules.anchors import Anchors
from rasm.typography.rules.plans import planned
from rasm.typography.shaping.corpus import Corpus
from rasm.typography.shaping.runs import Binary

# --- [CONSTANTS] ------------------------------------------------------------------------

NASKH = Face(family="Probe", style="Regular", genre=TextNaskh())
_BOUNDED = (
    pytest.param(10, id="peak", marks=pytest.mark.limit_memory("32 MB")),
    pytest.param(10, id="leaks", marks=pytest.mark.limit_leaks("0 B", filter_fn=fixture_cache_filter())),
    pytest.param(10, id="objects", marks=pytest.mark.limit_leaked_objects()),
)

# --- [OPERATIONS] -----------------------------------------------------------------------


def test_anchors_move_a_hamza_off_its_neighbour_and_drop_a_kasra_under_a_tail(rebuilt: functools.partial[Source]) -> None:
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
    source = rebuilt(NASKH, draw_ttf(glyphs), Anchors)
    dots = next(lookup for lookup in source.lookups if isinstance(lookup, Contextual))
    moved = next(
        single.mapping["uni0626.init"]
        for chain in dots.rules
        for names, applied in chain.input
        if names == ("uni0626.init",) and chain.lookahead == (("uni0627.fina",),)
        for single in applied
        if isinstance(single, Single)
    )
    assert dots.flags & LOOKUP_FLAG_IGNORE_MARKS
    assert source.drawn(moved).contours != source.drawn("uni0626.init").contours
    drops = next(lookup for lookup in source.lookups if isinstance(lookup, Lifts) and lookup.mark_filtering == frozenset({"uni0650"}))
    assert any(
        "uni0628.init" in chain.input[0][0] and chain.lookahead and "uni064A.fina" in chain.lookahead[0] and (adjustment := chain.input[1][1]) is not None and adjustment.dy < 0
        for chain in drops.rules
    )


def test_anchors_seat_a_below_mark_under_the_baseline_of_a_raised_letter(rebuilt: functools.partial[Source]) -> None:
    """An isolated hamza drawn over the baseline takes its kasratan under the baseline, where every other letter takes it."""
    glyphs = {"uni0627": (300, ((100, 0, 200, 700),)), "uni0621": (400, ((100, 150, 300, 350),)), "uni064D": (0, ((-60, -80, 60, 0),))}
    data = draw_ttf(glyphs)
    source = rebuilt(NASKH, data, Anchors, joinings=frozendict({0x0621: (Joining.NONE, "No_Joining_Group")}))
    assert [anchor.y <= 0 for anchor in source.named["uni0621"].anchors if anchor.name.startswith("bottom")] == [True, True]


def test_anchors_move_a_dot_group_no_further_than_its_height(rebuilt: functools.partial[Source]) -> None:
    """A dash under a final beh beside a stroke descending far below it keeps its seat, where clearing the stroke vertically would drop it under the stroke's foot."""
    glyphs = {
        "uni0627": (300, ((100, 0, 200, 700),)),
        "uni0628": (600, ((0, 0, 600, 150), (250, -300, 350, -200))),
        "uni0628.init": (600, ((0, 0, 600, 150), (0, -600, 10, 150))),
        "uni0628.fina": (600, ((0, 0, 600, 150), (0, -200, 590, -170))),
    }
    source = rebuilt(NASKH, draw_ttf(glyphs), Anchors)
    lowest = [box[1] for glyph in source.glyphs if glyph.name.text.startswith("uni0628.fina") for box in (source.bounds(glyph.name.text),) if box]
    assert min(lowest) >= -200 - 30


def test_anchors_separate_wide_marks_place_ligature_arms_and_propagate_components(corpus: Corpus, rebuilt: functools.partial[Source]) -> None:
    """Marks wider than the vowel tier attach to `_topwide`, two-arm ligatures place right-to-left component anchors with `caret_1` between their arms, and a composite mark snaps onto its base anchor."""
    glyphs = {
        "uni0627": (300, ((100, 0, 200, 700),)),
        "uni0644": (300, ((100, 0, 200, 700),)),
        "uni0644_uni0627": (700, ((50, 0, 650, 120), (100, 0, 180, 700), (500, 0, 580, 700))),
        "uni064E": (0, ((-40, 0, 40, 40),)),
        "uni0653": (0, ((-150, 0, 150, 40),)),
        "uni0622": (300, ((100, 0, 200, 700),)),
    }
    joinings = frozendict({0x0627: (Joining.RIGHT, "ALEF"), 0x0622: (Joining.RIGHT, "ALEF"), 0x0644: (Joining.DUAL, "LAM")})
    data = draw_ttf(glyphs, features="feature rlig { sub uni0644 uni0627 by uni0644_uni0627; } rlig;")
    source = rebuilt(NASKH, data, Anchors, joinings=joinings)
    assert source.named["uni064E"].anchor("_top").is_some()
    assert source.named["uni0653"].anchor("_topwide").is_some()

    liga = source.named["uni0644_uni0627"]
    (top1,), (top2,), (caret,) = (liga.anchor(name).to_list() for name in ("top_1", "top_2", "caret_1"))
    assert top1.x > caret.x > top2.x
    assert (top1.x, top2.x, caret.x) == (540.0, 140.0, 340.0)

    composite = source.replaced(msgspec.structs.replace(source.named["uni0622"], contours=(), components=(Component(name="uni0627"), Component(name="uni064E")), anchors=()))
    rule = Anchors(script=NASKH.genre.script, stack=NASKH.genre.stack_gap, clearance=NASKH.genre.clearance)
    anchored = settled(rule.applied(composite, original=Binary(data=data), corpus=corpus))
    _, mark_part = anchored.named["uni0622"].components
    assert (mark_part.transform[4], mark_part.transform[5]) == (150.0, 700.0)
    assert anchored.named["uni0622"].anchor("top").is_some()


# --- [MEMORY]


@pytest.fixture(scope="module")
def anchoring(corpus: Corpus) -> Callable[[], Source]:
    """Returns the plan's anchor rule applied to a fresh copy of an imported probe of the script's required letters, run once so every cache is warm before memray traces."""
    script = NASKH.genre.script
    data, rows, _ = probe_font(22, with_features=True, required=(script.stem, script.head, script.teeth, script.dotted))
    joinings = frozendict({code: (Joining(kind), group) for code, (kind, group) in rows.items()})
    source = settled(imported(data, NASKH, joinings))
    rule = next(step for step in planned(NASKH) if isinstance(step, Anchors))

    def applied() -> Source:
        return settled(rule.applied(msgspec.structs.replace(source), original=Binary(data=data), corpus=corpus, joinings=joinings))

    applied()
    return applied


@pytest.mark.parametrize("repeats", _BOUNDED)
def test_anchors_applied_again_stay_bounded_and_keep_nothing(anchoring: Callable[[], Source], repeats: int) -> None:
    """Repeated anchor passes over the same source peak under 32 MB, each equal to the first, and keep no native or Python allocation and no object past each result."""
    expected = anchoring()
    assert all(anchoring() == expected for _ in range(repeats))
