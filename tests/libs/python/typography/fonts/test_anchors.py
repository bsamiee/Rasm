"""Marks and dots placed from outlines: a hamza moved off its neighbor, a kasra dropped under a tail, marks seated under the baseline, and dots kept near their seat."""

from collections.abc import Callable
import copy

from rasm.fonts.builds import Build, drawn, Step
from rasm.fonts.corpora import Corpus
from rasm.fonts.faces import Face
from rasm.fonts.scripts.languages import Coverage
from rasm.fonts.sources.glyphs import Component, Source
from rasm.fonts.sources.outlines import Outline
from rasm.testing.fonts import draw_ttf
from rasm.testing.outcomes import settled

# --- [VALUES] ---------------------------------------------------------------------------

NASKH = Face(family="Probe", style="Regular", coverage=Coverage(texts=Corpus(prose=frozendict(fa=()))))

# --- [TESTS] ----------------------------------------------------------------------------


def test_a_hamza_moves_off_its_neighbor_and_a_kasra_drops_under_a_tail(stepped: Callable[[Face, bytes, Step], Source]) -> None:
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
    font = settled(Build.of(stepped(NASKH, draw_ttf(glyphs), Step.ANCHORS))).font
    assert ["uni0626.init" in font.shaped(text).names for text in ("ئي", "ئا", "ئِا")] == [True, False, False]
    seat, dropped = (next(glyph.y for glyph in font.shaped(text).glyphs if glyph.name == "uni0650") for text in ("بِا", "بِي"))
    assert dropped < seat


def test_a_mark_below_a_raised_letter_is_seated_under_the_baseline(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """An isolated hamza drawn over the baseline takes its kasratan under the baseline, where every other letter takes it."""
    glyphs = {"uni0627": (300, ((100, 0, 200, 700),)), "uni0621": (400, ((100, 150, 300, 350),)), "uni064D": (0, ((-60, -80, 60, 0),))}
    source = stepped(NASKH, draw_ttf(glyphs), Step.ANCHORS)
    assert [anchor.y <= 0 for anchor in source.named["uni0621"].anchors if anchor.name.startswith("bottom")] == [True, True]


def test_a_dot_group_moves_no_further_than_its_height(stepped: Callable[[Face, bytes, Step], Source]) -> None:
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


def test_a_ligature_takes_its_marks_letter_by_letter_and_a_composite_its_mark_on_its_base(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """The lam of `لا` is marked over its right arm and the alef over its left, the caret between them, and the mark of a letter composed with one sits on the anchor of the letter."""
    glyphs = {
        **dict.fromkeys(("uni0627", "uni0644", "uni0622"), (300, ((100, 0, 200, 700),))),
        "uni0644_uni0627": (700, ((50, 0, 650, 120), (100, 0, 180, 700), (500, 0, 580, 700))),
        "uni064E": (0, ((-40, 0, 40, 40),)),
    }
    source = stepped(NASKH, draw_ttf(glyphs, features="feature rlig { sub uni0644 uni0627 by uni0644_uni0627; } rlig;"), Step.ANCHORS)
    held = {anchor.name: anchor.x for anchor in source.named["uni0644_uni0627"].anchors}
    assert [held[name] for name in ("top_1", "top_2", "caret_1")] == [540.0, 140.0, 340.0]

    composite = source.replaced(copy.replace(source.named["uni0622"], outline=Outline(), components=(Component(name="uni0627"), Component(name="uni064E")), anchors=()))
    _, mark = settled(drawn(composite, steps=(Step.ANCHORS,))).named["uni0622"].components
    assert mark.transform[4:] == (150.0, 700.0)
