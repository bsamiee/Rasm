"""Kerning across ligatures, kashidas and vowels, and the metrics a compiled face takes from its drawing and its texts."""

from collections.abc import Callable
import copy

from fontTools.otlLib.builder import LOOKUP_FLAG_IGNORE_MARKS

from rasm.fonts.builds import Build, drawn, Step
from rasm.fonts.corpora import Corpus
from rasm.fonts.faces import Face
from rasm.fonts.opentype import OpenTypeFont
from rasm.fonts.scripts.languages import Coverage
from rasm.fonts.sources.glyphs import Anchor, Source
from rasm.fonts.sources.importing import imported
from rasm.fonts.sources.lookups import Adjustment, ValueRecord
from rasm.testing.fonts import draw_ttf
from rasm.testing.outcomes import settled

# --- [VALUES] ---------------------------------------------------------------------------

NASKH = Face(family="Probe", style="Regular", coverage=Coverage(texts=Corpus(prose=frozendict(fa=()))))

# --- [TESTS] ----------------------------------------------------------------------------

# --- [SPACING]


def test_spacing_kerns_a_ligature_ending_a_part_across_its_marks(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """A lam-alef ligature whose tail reaches 150 units past its origin under the next part is kerned more than those 150 units, clear of it, the pair matching across marks typed between."""
    glyphs = {
        "uni0627": (300, ((100, 0, 200, 700),)),
        "uni0644": (300, ((0, 0, 300, 700),)),
        "uni0644_uni0627": (600, ((-150, -100, 600, 0), (100, 0, 200, 700), (400, 0, 500, 700))),
        "uni0628": (600, ((0, 0, 600, 150),)),
        "uni0628.init": (600, ((0, 0, 600, 150),)),
    }
    source = stepped(NASKH, draw_ttf(glyphs, features="feature rlig { sub uni0644 uni0627 by uni0644_uni0627; } rlig;"), Step.SPACING)
    (kern,) = (lookup for lookup in source.lookups if isinstance(lookup, Adjustment))
    assert kern.flags & LOOKUP_FLAG_IGNORE_MARKS
    assert kern.rules["uni0644_uni0627", "uni0628.init"].x_advance > 150


def test_spacing_never_kerns_a_tatweel(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """A tatweel joins on both sides, so a kashida run stays one stroke and no pair parts it."""
    glyphs = {"uni0627": (300, ((100, 0, 200, 700),)), "uni0628": (600, ((0, 0, 600, 150),)), "uni0640": (300, ((-10, 0, 310, 100),))}
    source = stepped(NASKH, draw_ttf(glyphs), Step.SPACING)
    assert not any("uni0640" in pair for lookup in source.lookups if isinstance(lookup, Adjustment) for pair in lookup.rules)


def test_spacing_tightens_no_pair_into_the_vowels_its_letters_carry() -> None:
    """A loose waw before qaf tightens toward the rhythm alef sets only until a kasra under the qaf would meet the waw's descender."""
    glyphs = {"uni0627": (300, ((50, 0, 150, 700),)), "uni0648": (400, ((100, 0, 400, 300), (-200, -300, 400, -200))), "uni0642": (500, ((0, 0, 500, 300),)), "uni0650": (0, ((-60, -40, 60, 0),))}
    held = settled(imported(OpenTypeFont(data=draw_ttf(glyphs)), NASKH))
    anchored = held.replaced(
        copy.replace(held.named["uni0642"], anchors=(Anchor(name="bottom", x=450.0, y=-150.0),)), copy.replace(held.named["uni0650"], anchors=(Anchor(name="_bottom", x=0.0, y=0.0),))
    )
    bare, voweled = (
        next(lookup for lookup in settled(drawn(source, steps=(Step.SPACING,))).lookups if isinstance(lookup, Adjustment)).rules.get(("uni0648", "uni0642"), ValueRecord()).x_advance
        for source in (held, anchored)
    )
    assert bare < 0
    assert voweled > bare


# --- [METRICS]


def test_a_line_never_clips_prose_and_fits_marked_text_inside_its_band() -> None:
    """Marks reaching from -900 to 1500 stretch the line to 2.04 em at most with the prose from -100 to 700 inside it, a line of prose alone is padded to the least height, and Windows metrics cover every mark."""
    glyphs = {"uni0627": (300, ((100, -100, 200, 700),)), "uni064E": (0, ((-50, 1400, 50, 1500),)), "uni0650": (0, ((-50, -900, 50, -800),))}
    original = OpenTypeFont(data=draw_ttf(glyphs))
    marked, plain = (
        settled(imported(original, copy.replace(NASKH, coverage=Coverage(texts=Corpus(prose=frozendict(fa=("\u0627",)), marked=texts)))).bind(Build.of)).font.metrics
        for texts in (("\u0627\u064e", "\u0627\u0650"), ())
    )
    assert marked.ascender >= 700
    assert marked.descender <= -100
    assert (marked.line_height, plain.line_height) == (2040, 1700)
    assert (marked.win_ascent, marked.win_descent) == (1500, 900)


def test_heights_and_the_caret_of_a_slant_come_from_the_drawing() -> None:
    """The x and cap heights are the tops of `x` and `H`, as OS/2 defines them, and a slant of 12 degrees shifts the caret by its tangent at the alef's middle, 74 units at 350."""
    data = draw_ttf({"uni0627": (300, ((100, 0, 200, 700),)), "x": (500, ((50, 0, 450, 512),)), "H": (600, ((50, 0, 550, 734),))})
    metrics = settled(imported(OpenTypeFont(data=data), copy.replace(NASKH, style="Italic", italic_angle=12.0)).bind(Build.of)).font.metrics
    assert (metrics.x_height, metrics.cap_height, metrics.italic_angle, metrics.caret_offset) == (512, 734, 12.0, 74)
