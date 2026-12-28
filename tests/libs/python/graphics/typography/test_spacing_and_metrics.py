"""The word space and kerning across ligatures, kashidas and vowels, and the metrics a compiled face takes from its drawing and its texts."""

import functools

from fontTools.otlLib.builder import LOOKUP_FLAG_IGNORE_MARKS
import msgspec
import pytest

from rasm.testing.fonts import draw_ttf
from rasm.testing.outcomes import settled
from rasm.typography.builds import compiled, drawn, Step
from rasm.typography.compiled import CompiledFont
from rasm.typography.corpora import Corpus
from rasm.typography.faces import Face, OrnamentFace, Proportions
from rasm.typography.sources.glyphs import Anchor, Glyph, Source
from rasm.typography.sources.importing import imported
from rasm.typography.sources.lookups import ChainedAdjustment, PairAdjustment, ValueRecord
from rasm.typography.sources.names import GlyphName
from rasm.typography.sources.outlines import Box

# --- [VALUES] ---------------------------------------------------------------------------

NASKH = Face(family="Probe", style="Regular")

# --- [TESTS] ----------------------------------------------------------------------------

# --- [SPACING]


def test_spacing_kerns_a_ligature_ending_a_part_across_its_marks(stepped: functools.partial[Source]) -> None:
    """A lam-alef ligature whose tail reaches 150 units past its origin under the next part is kerned more than those 150 units, clear of it, the pair matching across marks typed between."""
    glyphs = {
        "uni0627": (300, ((100, 0, 200, 700),)),
        "uni0644": (300, ((0, 0, 300, 700),)),
        "uni0644_uni0627": (600, ((-150, -100, 600, 0), (100, 0, 200, 700), (400, 0, 500, 700))),
        "uni0628": (600, ((0, 0, 600, 150),)),
        "uni0628.init": (600, ((0, 0, 600, 150),)),
    }
    kern = next(
        lookup for lookup in stepped(NASKH, draw_ttf(glyphs, features="feature rlig { sub uni0644 uni0627 by uni0644_uni0627; } rlig;"), Step.SPACING).lookups if isinstance(lookup, PairAdjustment)
    )
    assert kern.flags & LOOKUP_FLAG_IGNORE_MARKS
    assert kern.values["uni0644_uni0627", "uni0628.init"].x_advance > 150


def test_spacing_never_kerns_a_tatweel(stepped: functools.partial[Source]) -> None:
    """A tatweel joins on both sides, so a kashida run stays one stroke and no pair parts it."""
    glyphs = {"uni0627": (300, ((100, 0, 200, 700),)), "uni0628": (600, ((0, 0, 600, 150),)), "uni0640": (300, ((-10, 0, 310, 100),))}
    source = stepped(NASKH, draw_ttf(glyphs), Step.SPACING)
    assert not any("uni0640" in pair for lookup in source.lookups if isinstance(lookup, PairAdjustment) for pair in lookup.values)


def test_spacing_tightens_no_pair_into_the_vowels_its_letters_carry(corpus: Corpus) -> None:
    """A loose waw before qaf tightens toward the rhythm alef sets only until a kasra under the qaf would meet the waw's descender."""
    glyphs = {"uni0627": (300, ((50, 0, 150, 700),)), "uni0648": (400, ((100, 0, 400, 300), (-200, -300, 400, -200))), "uni0642": (500, ((0, 0, 500, 300),)), "uni0650": (0, ((-60, -40, 60, 0),))}
    original = CompiledFont(data=draw_ttf(glyphs))
    held = settled(imported(original, NASKH))
    anchored = held.replaced(
        msgspec.structs.replace(held.named["uni0642"], anchors=(Anchor(name="bottom", x=450.0, y=-150.0),)),
        msgspec.structs.replace(held.named["uni0650"], anchors=(Anchor(name="_bottom", x=0.0, y=0.0),)),
    )
    bare, voweled = (
        next(lookup for lookup in settled(drawn(source, original, corpus=corpus, steps=(Step.SPACING,))).lookups if isinstance(lookup, PairAdjustment))
        .values.get(("uni0648", "uni0642"), ValueRecord())
        .x_advance
        for source in (held, anchored)
    )
    assert bare < 0
    assert voweled > bare


def test_spacing_sets_word_space_and_widens_it_under_wide_marks(stepped: functools.partial[Source]) -> None:
    """When a mark wider than the word space plus clearances sits on a space, `kern` widens the space evenly on both sides."""
    glyphs = {"space": (300, ()), "uni0627": (300, ((100, 0, 200, 700),)), "uni0653": (0, ((-200, 0, 200, 50),))}
    source = stepped(NASKH, draw_ttf(glyphs), Step.SPACING)
    assert source.named["space"].advance == pytest.approx(213.0)
    widens = next(lookup for lookup in source.lookups if isinstance(lookup, ChainedAdjustment) and "kern" in lookup.features)
    (rule,) = widens.rules
    adjustment = rule.input[0][1]
    assert adjustment is not None
    assert (adjustment.x_placement, adjustment.x_advance) == (124, 247)


# --- [METRICS]


def test_an_ornament_set_covers_its_art_and_keeps_its_line(corpus: Corpus) -> None:
    """An ornament face's Windows metrics reach the top of its art at 900 and its line's 300 descent, the art's 200 under the baseline inside it."""
    original = CompiledFont(data=draw_ttf({"uniE000": (1000, ((0, -200, 1000, 900),))}))
    metrics = settled(compiled(settled(imported(original, OrnamentFace(family="Probe", style="Regular"))), corpus=corpus)).font.metrics
    assert (metrics.win_ascent, metrics.win_descent, metrics.line_pitch) == (900, 300, 1100)


def test_a_line_never_clips_prose_and_fits_marked_text_inside_its_band(corpus: Corpus) -> None:
    """Marks reaching from -900 to 1500 stretch the line to 2.04 em at most with the prose from -100 to 700 inside it, a short line is padded to the least pitch with its odd unit above, and Windows metrics cover every mark."""
    glyphs = {"uni0627": (300, ((100, -100, 200, 700),)), "uni064E": (0, ((-50, 1400, 50, 1500),)), "uni0650": (0, ((-50, -900, 50, -800),))}
    original = CompiledFont(data=draw_ttf(glyphs))
    plain = msgspec.structs.replace(corpus, prose=frozendict(fa=("\u0627",)))

    def line(pitch: tuple[float, float], texts: Corpus, /) -> tuple[int, int, int, int]:
        face = Face(family="Probe", style="Regular", proportions=Proportions(line_pitch=pitch))
        metrics = settled(compiled(settled(imported(original, face)), corpus=texts)).font.metrics
        return metrics.ascender, metrics.descender, metrics.win_ascent, metrics.win_descent

    ascender, descender, *windows = line((1.70, 2.04), msgspec.structs.replace(plain, marked=("\u0627\u064e", "\u0627\u0650")))
    assert ascender >= 700
    assert descender <= -100
    assert ascender - descender <= 2040
    assert windows == [1500, 900]

    ascender, descender, *_ = line((1.701, 2.04), plain)
    assert ascender - descender == 1701
    assert (ascender - 700) - (-100 - descender) == 1


def test_heights_slant_and_lowest_size_come_from_the_drawing(corpus: Corpus) -> None:
    """The x and cap heights are the tops of `x` and `H`, a meem's counter of 100 units is a pixel wide from 10 ppem, and a slant of 12 degrees shifts the caret by its tangent at the alef's middle, 74 units at 350."""
    data = draw_ttf({"uni0627": (300, ((100, 0, 200, 700),)), "x": (500, ((50, 0, 450, 512),)), "H": (600, ((50, 0, 550, 734),))})
    base = settled(imported(CompiledFont(data=data), Face(family="Probe", style="Italic", italic_angle=12.0)))
    meem = Glyph.of(GlyphName(stem=(0x0645,)), 500, outline=Box(0, 0, 400, 400).outline - Box(150, 150, 250, 250).outline)
    metrics = settled(compiled(base.replaced(meem), corpus=corpus)).font.metrics
    assert (metrics.x_height, metrics.cap_height, metrics.lowest_ppem) == (512, 734, 10)
    assert (metrics.italic_angle, metrics.caret_offset) == (12.0, 74)
