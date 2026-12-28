"""Marks and dots placed from outlines: a hamza moved off its neighbour, a kasra dropped under a tail, marks seated under the baseline, and dots kept near their seat."""

from collections.abc import Callable
import copy

import pytest

from rasm.fonts.builds import Build, drawn, Step
from rasm.fonts.corpora import Corpus
from rasm.fonts.faces import Face
from rasm.fonts.opentype import OpenTypeFont
from rasm.fonts.scripts.languages import Coverage
from rasm.fonts.sources.glyphs import Component, Source
from rasm.fonts.sources.importing import imported
from rasm.fonts.sources.outlines import Outline
from rasm.testing.fonts import draw_ttf, probe_font
from rasm.testing.outcomes import settled

# --- [VALUES] ---------------------------------------------------------------------------

NASKH = Face(family="Probe", style="Regular", coverage=Coverage(texts=Corpus(prose=frozendict(fa=()))))

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="module")
def anchoring() -> Callable[[], Source]:
    """Returns the steps that anchor marks and move them clear, over a fresh copy of an imported probe of the script's required letters, run once so every cache is warm before memray traces."""
    script = NASKH.script
    data, _ = probe_font(22, required=(script.stem, script.head, script.teeth, script.dotted))
    source = settled(imported(OpenTypeFont(data=data), NASKH))

    def applied() -> Source:
        return settled(drawn(copy.replace(source), steps=(Step.ANCHORS, Step.CLEARANCE)))

    applied()
    return applied


# --- [TESTS] ----------------------------------------------------------------------------


def test_anchors_move_a_hamza_off_its_neighbour_and_drop_a_kasra_under_a_tail() -> None:
    """The hamza of `ئ` moves where the alef after it would touch it, a kasra typed between them or not, and a kasra set over a yeh's returning tail hangs lower than one beside an alef."""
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
    font = settled(imported(OpenTypeFont(data=draw_ttf(glyphs)), NASKH).bind(lambda source: drawn(source, steps=(Step.ANCHORS, Step.CLEARANCE))).bind(Build.of)).font
    assert ["uni0626.init" in font.shaped(text).names for text in ("ئي", "ئا", "ئِا")] == [True, False, False]
    assert font.outline(font.shaped("ئا").names[-1]) != font.outline("uni0626.init")
    seat, dropped = (next(glyph.y for glyph in font.shaped(text).glyphs if glyph.name.startswith("uni0650")) for text in ("بِا", "بِي"))
    assert dropped < seat


def test_anchors_seat_a_below_mark_under_the_baseline_of_a_raised_letter(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """An isolated hamza drawn over the baseline takes its kasratan under the baseline, where every other letter takes it."""
    glyphs = {"uni0627": (300, ((100, 0, 200, 700),)), "uni0621": (400, ((100, 150, 300, 350),)), "uni064D": (0, ((-60, -80, 60, 0),))}
    source = stepped(NASKH, draw_ttf(glyphs), Step.ANCHORS)
    assert {anchor.name: anchor.y <= 0 for anchor in source.named["uni0621"].anchors if anchor.name.startswith("bottom")} == {"bottom": True, "bottomwide": True, "bottomsign": True}


def test_anchors_move_a_dot_group_no_further_than_its_height(stepped: Callable[[Face, bytes, Step], Source]) -> None:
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


def test_anchors_separate_wide_marks_place_ligature_arms_and_propagate_components(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """A mark wider than the vowels takes an anchor of its own, the lam of `لا` is marked over its right arm and the alef over its left with the caret between them, and the mark of a composed letter sits on the anchor of its base, the clearance of 0.03 em over its top."""
    glyphs = {
        **dict.fromkeys(("uni0627", "uni0644", "uni0622"), (300, ((100, 0, 200, 700),))),
        "uni0644_uni0627": (700, ((50, 0, 650, 120), (100, 0, 180, 700), (500, 0, 580, 700))),
        "uni064E": (0, ((-40, 0, 40, 40),)),
        "uni0653": (0, ((-150, 0, 150, 40),)),
    }
    source = stepped(NASKH, draw_ttf(glyphs, features="feature rlig { sub uni0644 uni0627 by uni0644_uni0627; } rlig;"), Step.ANCHORS)
    assert source.named["uni064E"].anchor("_top").is_some()
    assert source.named["uni0653"].anchor("_topwide").is_some()
    held = {anchor.name: anchor.x for anchor in source.named["uni0644_uni0627"].anchors}
    assert [held[name] for name in ("top_1", "top_2", "caret_1")] == [540.0, 140.0, 340.0]

    composite = source.replaced(copy.replace(source.named["uni0622"], outline=Outline(), components=(Component(name="uni0627"), Component(name="uni064E")), anchors=()))
    composed = settled(drawn(composite, steps=(Step.ANCHORS,))).named["uni0622"]
    _, mark = composed.components
    assert mark.transform[4:] == (150.0, 730.0)
    assert composed.anchor("top").is_some()


def test_a_vowel_stays_on_the_shadda_that_moves_off_a_tall_neighbour() -> None:
    """A shadda reaching 20 units into the alef beside its narrow dal is lifted over it, and the fatha on it follows, its foot the 30 units of the stack gap over the shadda's 100. A lift applied after the fatha is seated would leave it inside the shadda."""
    glyphs = {"uni0627": (200, ((50, 0, 150, 700),)), "uni062F": (200, ((70, 0, 130, 300),)), "uni0651": (0, ((-170, 0, 170, 100),)), "uni064E": (0, ((-100, 0, 100, 40),))}
    font = settled(imported(OpenTypeFont(data=draw_ttf(glyphs)), NASKH).bind(lambda source: drawn(source, steps=(Step.ANCHORS, Step.CLEARANCE))).bind(Build.of)).font
    seat, moved = ({glyph.name.partition(".")[0]: glyph for glyph in font.shaped(text).glyphs} for text in ("\u062f\u0651\u064e", "\u0627\u062f\u0651\u064e"))
    assert moved["uni0651"].y > seat["uni0651"].y
    assert all(held["uni064E"].y - held["uni0651"].y == 130 for held in (seat, moved))


@pytest.mark.limit_memory("32 MB")
def test_repeated_anchoring_is_deterministic_within_memory_budget(anchoring: Callable[[], Source]) -> None:
    """Repeated anchor passes preserve the output within the peak memory budget."""
    expected = anchoring()
    assert all(anchoring() == expected for _ in range(10))
