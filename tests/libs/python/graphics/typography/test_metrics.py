"""Horizontal metrics of the `Spacing` rebuild, its kerning across ligatures, tatweels, and vowels, and the vertical metrics `Metrics` measures for an ornament face."""

import functools
from io import BytesIO

from fontTools.otlLib.builder import LOOKUP_FLAG_IGNORE_MARKS
from fontTools.ttLib import TTFont
import msgspec
import pytest

from rasm.testing import settled
from rasm.typography.faces.declaration import Face, OrnamentFace, Sheared, TextNaskh
from rasm.typography.faces.glyphs import Anchor, Joining, Letter, Point, Source
from rasm.typography.faces.importing import imported
from rasm.typography.faces.layout import Lifts, Pairs
from rasm.typography.rules.metrics import Metrics, Records
from rasm.typography.rules.plans import planned
from rasm.typography.rules.spacing import Spacing
from rasm.typography.shaping.corpus import Corpus
from rasm.typography.shaping.runs import Binary

# --- [CONSTANTS] ------------------------------------------------------------------------

NASKH = Face(family="Probe", style="Regular", genre=TextNaskh())

# --- [OPERATIONS] -----------------------------------------------------------------------


def test_spacing_kerns_a_ligature_ending_a_part_across_its_marks(arabic_probe: functools.partial[bytes], rebuilt: functools.partial[Source]) -> None:
    """A lam-alef ligature whose tail reaches 150 units past its origin under the next part is kerned more than those 150 units, clear of it, the pair matching across marks typed between."""
    glyphs = {
        "uni0627": (300, ((100, 0, 200, 700),)),
        "uni0644": (300, ((0, 0, 300, 700),)),
        "uni0644_uni0627": (600, ((-150, -100, 600, 0), (100, 0, 200, 700), (400, 0, 500, 700))),
        "uni0628": (600, ((0, 0, 600, 150),)),
        "uni0628.init": (600, ((0, 0, 600, 150),)),
    }
    kern = next(lookup for lookup in rebuilt(NASKH, arabic_probe(glyphs, features="feature rlig { sub uni0644 uni0627 by uni0644_uni0627; } rlig;"), Spacing).lookups if isinstance(lookup, Pairs))
    assert kern.flags & LOOKUP_FLAG_IGNORE_MARKS
    assert kern.values["uni0644_uni0627", "uni0628.init"].advance > 150


def test_spacing_never_kerns_a_tatweel(arabic_probe: functools.partial[bytes], rebuilt: functools.partial[Source]) -> None:
    """A tatweel joins on both sides, so a kashida run stays one stroke and no pair parts it."""
    glyphs = {"uni0627": (300, ((100, 0, 200, 700),)), "uni0628": (600, ((0, 0, 600, 150),)), "uni0640": (300, ((-10, 0, 310, 100),))}
    joinings = frozendict({0x0640: (Joining.CAUSING, "No_Joining_Group"), 0x0628: (Joining.DUAL, "BEH")})
    source = rebuilt(NASKH, arabic_probe(glyphs), Spacing, joinings=joinings)
    assert not any("uni0640" in pair for lookup in source.lookups if isinstance(lookup, Pairs) for pair in lookup.values)


def test_spacing_tightens_no_pair_into_the_vowels_its_letters_carry(arabic_probe: functools.partial[bytes], corpus: Corpus) -> None:
    """A loose waw before qaf tightens toward the rhythm alef sets only until a kasra under the qaf would meet the waw's descender."""
    glyphs = {"uni0627": (300, ((50, 0, 150, 700),)), "uni0648": (400, ((100, 0, 400, 300), (-200, -300, 400, -200))), "uni0642": (500, ((0, 0, 500, 300),)), "uni0650": (0, ((-60, -40, 60, 0),))}
    data = arabic_probe(glyphs)
    rule = next(rule for rule in planned(NASKH) if isinstance(rule, Spacing))
    held = settled(imported(data, NASKH, frozendict({0x0627: (Joining.RIGHT, "ALEF"), 0x0648: (Joining.RIGHT, "WAW"), 0x0642: (Joining.DUAL, "QAF")})))
    anchored = held.replaced(
        msgspec.structs.replace(held.named["uni0642"], anchors=(Anchor(name="bottom", x=450.0, y=-150.0),)),
        msgspec.structs.replace(held.named["uni0650"], anchors=(Anchor(name="_bottom", x=0.0, y=0.0),)),
    )
    bare, voweled = (
        next(lookup for lookup in settled(rule.applied(source, original=Binary(data=data), corpus=corpus)).lookups if isinstance(lookup, Pairs)).values.get(("uni0648", "uni0642"))
        for source in (held, anchored)
    )
    assert bare is not None
    assert bare.advance < 0
    assert voweled is None or voweled.advance > bare.advance


def test_ornament_win_metrics_cover_its_art_and_its_line(arabic_probe: functools.partial[bytes], corpus: Corpus) -> None:
    """An ornament face's win metrics reach the top of its art at 900 and its line's 300 descent, the art's 200 under the baseline inside it."""
    data = arabic_probe({"uniE000": (1000, ((0, -200, 1000, 900),))})
    face = OrnamentFace(family="Probe", style="Regular")
    rule = next(rule for rule in planned(face) if isinstance(rule, Metrics))
    vertical = rule.measured(settled(imported(data, face, frozendict())), corpus=corpus, binary=Binary(data=TTFont(BytesIO(data))))
    assert (vertical.win_ascent, vertical.win_descent) == (900, 300)


def test_spacing_sets_word_space_and_widens_it_under_wide_marks(arabic_probe: functools.partial[bytes], rebuilt: functools.partial[Source]) -> None:
    """When a mark wider than the word space plus clearances sits on a space, `Spacing` emits a `kern` lift widening the space symmetrically."""
    glyphs = {"space": (300, ()), "uni0627": (300, ((100, 0, 200, 700),)), "uni0653": (0, ((-200, 0, 200, 50),))}
    source = rebuilt(NASKH, arabic_probe(glyphs), Spacing)
    assert source.named["space"].advance == pytest.approx(213.0)
    widens = next(lookup for lookup in source.lookups if isinstance(lookup, Lifts) and "kern" in lookup.features)
    (rule,) = widens.rules
    adjustment = rule.input[0][1]
    assert adjustment is not None
    assert (adjustment.dx, adjustment.advance) == (124, 247)


def test_metrics_clamps_marked_pitch_to_budget_and_pads_short_pitch_symmetrically(arabic_probe: functools.partial[bytes], corpus: Corpus) -> None:
    """`Metrics` never clips plain prose, clamps tall marked runs inside `pitch[1]`, pads short runs to `pitch[0]` with any odd unit on top, and keeps win over every glyph and run."""
    glyphs = {"uni0627": (300, ((100, -100, 200, 700),)), "uni064E": (0, ((-50, 1400, 50, 1500),)), "uni0650": (0, ((-50, -900, 50, -800),))}
    data = arabic_probe(glyphs)
    source = settled(imported(data, NASKH, frozendict()))
    binary = Binary(data=TTFont(BytesIO(data)))

    tall = Metrics(pitch=(1.70, 2.04)).measured(source, corpus=msgspec.structs.replace(corpus, prose=frozendict({"fa": ("\u0627",)}), marked=("\u0627\u064e", "\u0627\u0650")), binary=binary)
    assert tall.ascender >= 700
    assert tall.descender <= -100
    assert tall.ascender - tall.descender <= 2040
    assert (tall.win_ascent, tall.win_descent) == (1500, 900)

    short = Metrics(pitch=(1.701, 2.04)).measured(source, corpus=msgspec.structs.replace(corpus, prose=frozendict({"fa": ("\u0627",)})), binary=binary)
    assert short.ascender - short.descender == 1701
    assert (short.ascender - 700) - (-100 - short.descender) == 1


def test_records_measures_lowest_ppem_heights_and_sheared_caret_offset(arabic_probe: functools.partial[bytes], corpus: Corpus) -> None:
    """`Records` derives `lowest_ppem` from median counter diameter, reads `x`/`H` tops, and computes `caret_offset` from `tan(slant) * stem_mid_y`."""
    outer, inner = (0, 0, 400, 400), (150, 150, 250, 250)
    data = arabic_probe({"uni0627": (300, ((100, 0, 200, 700),)), "x": (500, ((50, 0, 450, 512),)), "H": (600, ((50, 0, 550, 734),))})
    sheared = Face(family="Probe", style="Italic", genre=TextNaskh(), treatments=(Sheared(angle=12.0),))
    base = settled(imported(data, sheared, frozendict()))
    meem_contours = (
        (Point(x=outer[0], y=outer[1]), Point(x=outer[2], y=outer[1]), Point(x=outer[2], y=outer[3]), Point(x=outer[0], y=outer[3])),
        (Point(x=inner[0], y=inner[1]), Point(x=inner[0], y=inner[3]), Point(x=inner[2], y=inner[3]), Point(x=inner[2], y=inner[1])),
    )
    meem = msgspec.structs.replace(
        base.named["uni0627"],
        name=msgspec.structs.replace(base.named["uni0627"].name, stem=(0x0645,)),
        role=Letter(joining=Joining.DUAL, form=base.named["uni0627"].name.form),
        codes=frozenset({0x0645}),
        contours=meem_contours,
    )
    rule = next(item for item in planned(sheared) if isinstance(item, Records))
    done = settled(rule.applied(base.replaced(meem), original=Binary(data=data), corpus=corpus))
    assert (done.metrics.x_height, done.metrics.cap_height) == (512, 734)
    assert done.metrics.lowest_ppem == 10
    assert done.metrics.italic_angle == 12.0
    assert done.metrics.caret_offset == 74
