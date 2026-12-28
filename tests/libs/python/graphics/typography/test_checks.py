"""What each check finds in a font drawn to miss it, what it leaves alone beside that, and which checks a face takes."""

from functools import partial

import msgspec
import pytest

from rasm.testing.fonts import draw_ttf
from rasm.testing.outcomes import settled
from rasm.typography.approvals import ShapingTests
from rasm.typography.checks import Check, checked, Finding
from rasm.typography.compiled import CompiledFont
from rasm.typography.corpora import Corpus
from rasm.typography.faces import Effect, Face, OrnamentFace, Proportions
from rasm.typography.scripts.coverage import Coverage

# --- [VALUES] ---------------------------------------------------------------------------

NASKH = Face(family="Probe", style="Regular")
BEH = {"uni0628": (600, ((0, 0, 600, 150), (265, -200, 335, -130)))}

# --- [OPERATIONS] -----------------------------------------------------------------------


def _found(check: Check, data: bytes, corpus: Corpus, /, *, face: Face | OrnamentFace = NASKH, original: bytes | None = None, shapers: tuple[str, ...] = ("ot",)) -> tuple[Finding, ...]:
    """Runs one check on a font, its own original where none is given."""
    font = CompiledFont(data=data)
    return settled(checked(font, face, original=font if original is None else CompiledFont(data=original), corpus=corpus, checks=(check,), shapers=shapers))


def _subjects(findings: tuple[Finding, ...], /) -> tuple[str, ...]:
    return tuple(finding.subject for finding in findings)


# --- [TESTS] ----------------------------------------------------------------------------

# --- [TEXT]


def test_missing_glyphs_are_counted_under_every_language_and_an_absent_shaper_is_its_own_finding(corpus: Corpus) -> None:
    """A line the font draws passes, a letter it lacks is found under Persian and the default language, and a shaper HarfBuzz was built without is named."""
    data = draw_ttf({"a": (400, ((0, 0, 350, 500),))})
    drawn, lacking = (msgspec.structs.replace(corpus, prose=frozendict(fa=(line,))) for line in ("a", "ab"))
    assert not _found(Check.MISSING_GLYPHS, data, drawn)
    assert [(finding.subject, finding.measured) for finding in _found(Check.MISSING_GLYPHS, data, lacking)] == [("ab under ot fa", 1.0), ("ab under ot dflt", 1.0)]
    assert {finding.bound for finding in _found(Check.MISSING_GLYPHS, data, drawn, shapers=("absent",))} == {"available shaper"}


def test_characters_finds_a_missing_letter_and_one_outside_the_coverage(corpus: Corpus) -> None:
    """A required alef the font lacks is found, as are a Cyrillic and a Chinese character no kept block holds, while Latin and an excluded Private Use character pass."""
    data = draw_ttf(dict.fromkeys(("uni0628", "A", "uniE000", "uni4E00", "uni0410"), (500, ((0, 0, 400, 100),))))
    face = Face(family="Probe", style="Regular", coverage=Coverage(languages=(), characters=frozenset({0x0627, 0x0628})))
    assert [(finding.subject, finding.measured) for finding in _found(Check.CHARACTERS, data, corpus, face=face)] == [("U+0627", "unmapped"), ("U+0410", "mapped"), ("U+4E00", "mapped")]


def test_shaping_is_checked_only_against_an_approval(corpus: Corpus) -> None:
    """A font without approved shaping gives no finding, and one shaping a line at another advance than the approved one does."""
    glyphs = {"a": (400, ((0, 0, 350, 500),))}
    font, wider = (CompiledFont(data=draw_ttf(held)) for held in (glyphs, {"a": (500, glyphs["a"][1])}))
    texts = msgspec.structs.replace(corpus, prose=frozendict(fa=("a",)))
    run = partial(checked, wider, NASKH, original=font, corpus=texts, checks=(Check.SHAPING,))
    assert not settled(run())
    assert set(_subjects(settled(run(approved=ShapingTests.of(font, texts))))) == {"a"}


# --- [LETTERS]


def test_marks_and_dots_are_read_on_every_form_of_a_letter(corpus: Corpus) -> None:
    """A damma 90 units over a fatha is found on all four forms of beh, and a medial beh without its dot on that form alone, as joiners that open a form merge into its cluster."""
    glyphs = dict.fromkeys(("uni0628", "uni0628.init", "uni0628.medi", "uni0628.fina"), BEH["uni0628"]) | dict.fromkeys(("uni064E", "uni064F"), (0, ((-40, 0, 40, 50),))) | {"uni200D": (0, ())}
    aligned_fea = (
        "markClass uni064E <anchor 0 0> @A;\nmarkClass uni064F <anchor 0 0> @B;\n"
        "feature mark { pos base [uni0628 uni0628.init uni0628.medi uni0628.fina] <anchor 300 250> mark @A <anchor 300 260> mark @B; } mark;\n"
        "table GDEF { GlyphClassDef [uni0628 uni0628.init uni0628.medi uni0628.fina], , [uni064E uni064F], ; } GDEF;"
    )
    shifted_fea = aligned_fea.replace("260", "350")
    active = msgspec.structs.replace(corpus, letters=(0x0628,), vowels=("\u064e", "\u064f"))
    assert not _found(Check.MARK_LINE, draw_ttf(glyphs, features=aligned_fea), active)
    assert _subjects(_found(Check.MARK_LINE, draw_ttf(glyphs, features=shifted_fea), active)) == ("uni0628", "uni0628.init", "uni0628.medi", "uni0628.fina")

    lost_medi_dot = glyphs | {"uni0628.medi": (600, ((0, 0, 600, 150),))}
    assert _subjects(_found(Check.DOTS, draw_ttf(lost_medi_dot), active, original=draw_ttf(glyphs))) == ("uni0628.medi",)


@pytest.mark.parametrize(
    "liga_rect, expected_aspects",
    [
        pytest.param((0, 0, 500, 600), (), id="healthy-ligature"),
        pytest.param((0, 0, 500, 50), ("uni0644_uni0627 area",), id="collapsed-area"),
        pytest.param((0, 0, 100, 600), ("uni0644_uni0627 area", "uni0644_uni0627 span"), id="collapsed-area-and-span"),
    ],
)
def test_a_ligature_fills_its_letters_area_and_its_advance(corpus: Corpus, liga_rect: tuple[int, int, int, int], expected_aspects: tuple[str, ...]) -> None:
    """A ligature drawn at a tenth of its two letters' area is found, and one narrower than half its advance is found for that as well."""
    glyphs = {"uni0644": (300, ((0, 0, 200, 600),)), "uni0627": (300, ((0, 0, 200, 600),)), "uni0644_uni0627": (600, (liga_rect,))}
    data = draw_ttf(glyphs, features="feature rlig { sub uni0644 uni0627 by uni0644_uni0627; } rlig;")
    assert _subjects(_found(Check.LIGATURES, data, corpus)) == expected_aspects


def test_kerning_two_joined_letters_apart_is_found(corpus: Corpus) -> None:
    """A pair joined without kerning passes, and one `kern` moves by 60 of 1000 units is found with that distance."""
    glyphs = {"uni0628": (500, ((0, 0, 500, 150),)), "uni0628.init": (500, ((0, 0, 500, 150),)), "uni0627": (300, ((100, 0, 200, 700),)), "uni0627.fina": (300, ((100, 0, 300, 700),))}
    kerned_fea = "feature kern { pos uni0628.init <-60 0 -60 0> uni0627.fina <0 0 0 0>; } kern;"
    active = msgspec.structs.replace(corpus, words=("با",))
    assert not _found(Check.JOIN_KERNING, draw_ttf(glyphs), active)
    (finding,) = _found(Check.JOIN_KERNING, draw_ttf(glyphs, features=kerned_fea), active)
    assert abs(float(finding.measured)) == pytest.approx(0.06)


def test_a_tail_under_the_next_part_is_found(corpus: Corpus) -> None:
    """A returning yeh drawn under the next part, the collision across ZWNJ no published checker reports."""
    glyphs = {"uni06CC": (400, ((-300, -100, 400, 100),)), "uni062E": (400, ((0, 0, 400, 300),))}
    assert _subjects(_found(Check.LETTER_CLEARANCE, draw_ttf(glyphs), msgspec.structs.replace(corpus, zwnj=("یخ",)))) == ("uni062E uni06CC in یخ",)


def test_mark_side_finds_a_kasra_over_the_baseline(corpus: Corpus) -> None:
    """A kasra seated above the baseline, as Mansub's original seats it on `لا`."""
    glyphs = {"uni0628": (600, ((0, 0, 600, 150),)), "uni0650": (0, ((-50, 0, 50, 50),))}
    features = "markClass uni0650 <anchor 0 0> @BELOW;\nfeature mark { pos base uni0628 <anchor 300 100> mark @BELOW; } mark;\ntable GDEF { GlyphClassDef [uni0628], , [uni0650], ; } GDEF;"
    assert _subjects(_found(Check.MARK_SIDE, draw_ttf(glyphs, features=features), msgspec.structs.replace(corpus, ligatures=("بِ",)))) == ("uni0650 in بِ",)


@pytest.mark.parametrize("stroke,found", [((-11, 0, 100, 150), ()), ((-11, 200, 100, 350), ("uni0627.fina uni0628.init in با",))])
def test_mark_clearance_reads_a_stencil_stroke_at_a_join_as_body(corpus: Corpus, stroke: tuple[int, int, int, int], found: tuple[str, ...]) -> None:
    """A piece of dot size crossing the baseline at its joining edge is a stencil face's joining stroke and overlaps its neighbour by the join, one above the baseline a loose piece colliding with it."""
    glyphs = {
        "uni0628": (600, ((0, 0, 600, 150), (265, -200, 335, -130))),
        "uni0628.init": (600, ((120, 0, 600, 150), stroke, (300, -200, 370, -130))),
        "uni0627": (200, ((50, 0, 150, 700),)),
        "uni0627.fina": (200, ((50, 0, 200, 700),)),
    }
    assert _subjects(_found(Check.MARK_CLEARANCE, draw_ttf(glyphs), msgspec.structs.replace(corpus, words=("با",)))) == found


@pytest.mark.parametrize("reach,found", [pytest.param(12, (), id="overlap-at-floor"), pytest.param(11, ("ab at 12 ppem",), id="overlap-under-floor")])
def test_a_join_overlapping_by_the_least_reach_composites_at_or_above_the_band_floor(corpus: Corpus, reach: int, found: tuple[str, ...]) -> None:
    """Two glyphs overlapping by twice the reach about the middle of a 12 ppem pixel composite at the 0.87 band floor from 12 units each, the overlap `(1 - 2 * sqrt(1 - 0.87)) / 24` em rounded up, and under it from 11."""
    glyphs = {"a": (542, ((0, 0, 542 + reach, 833),)), "b": (500, ((-reach, 0, 500, 833),))}
    face = Face(family="Probe", style="Regular", proportions=Proportions(join_density=(0.87, 1.58), join_sizes=(12,)))
    assert _subjects(_found(Check.JOINS, draw_ttf(glyphs), msgspec.structs.replace(corpus, joins=("ab",)), face=face)) == found


@pytest.mark.parametrize("tail,dots,found", [((100, 850, 160, 871), 2, ()), ((100, 850, 161, 870), 1, ("uni062A",))])
def test_a_piece_at_the_size_of_a_fragment_is_the_same_piece_and_a_lost_dot_is_found(corpus: Corpus, tail: tuple[int, int, int, int], dots: int, found: tuple[str, ...]) -> None:
    """A wasla tail at a quarter nuqta in the original and just over it in the build is the same piece, as on Sorb's `ٱ`, and a teh drawn with one dot loses one."""
    stem, head, teh = (100, 0, 160, 700), (60, 760, 260, 820), ((0, 0, 600, 150), (200, 250, 270, 320), (330, 250, 400, 320))
    original = draw_ttf(BEH | {"uni062A": (600, teh), "uni0671": (300, (stem, head, (100, 850, 161, 870)))})
    built = draw_ttf(BEH | {"uni062A": (600, teh[: 1 + dots]), "uni0671": (300, (stem, head, tail))})
    assert _subjects(_found(Check.DOTS, built, msgspec.structs.replace(corpus, letters=(0x0628, 0x062A, 0x0671)), original=original)) == found


# --- [FONT]


def test_two_alike_digits_of_one_language_are_found_and_shared_ones_across_languages_pass(corpus: Corpus) -> None:
    """A Persian zero drawn as the Arabic one passes, as the two languages share it, and a Persian one drawn as the Persian zero is found."""
    zero, one = (400, ((50, 0, 350, 400),)), (400, ((150, 0, 250, 600),))
    assert not _found(Check.DIGITS, draw_ttf({"uni06F0": zero, "uni06F1": one, "uni0660": zero}), corpus)
    assert _subjects(_found(Check.DIGITS, draw_ttf({"uni06F0": zero, "uni06F1": zero}), corpus)) == ("uni06F0 uni06F1",)


def test_the_line_stays_in_its_band_and_the_windows_metrics_cover_every_glyph(corpus: Corpus) -> None:
    """A 1.1 em line passes a band around it and misses one from 1.5, and a glyph drawn past the ascent of 800 and the descent of 300 is found on both sides."""
    banded, loose = (Face(family="Probe", style="Regular", proportions=Proportions(line_pitch=pitch)) for pitch in ((1.0, 1.2), (1.5, 2.0)))
    assert not _found(Check.LINE_METRICS, draw_ttf({"a": (500, ((0, -200, 400, 700),))}), corpus, face=banded)
    assert _subjects(_found(Check.LINE_METRICS, draw_ttf({"a": (500, ((0, -400, 400, 950),))}), corpus, face=loose)) == ("line pitch", "win ascent at a", "win descent at a")


@pytest.mark.parametrize(
    "face, left_out",
    [
        pytest.param(NASKH, set(), id="plain"),
        pytest.param(Face(family="Probe", style="Regular", effects=(Effect.OUTLINE,)), {Check.JOINS, Check.DOTS}, id="outline"),
        pytest.param(Face(family="Probe", style="Regular", effects=(Effect.DOT_MATRIX,)), {Check.DOTS}, id="dot-matrix"),
        pytest.param(Face(family="Probe", style="Italic", italic_angle=10.0), {Check.DOTS}, id="italic"),
        pytest.param(OrnamentFace(family="Flora", style="Regular"), set(Check) - {Check.CHARACTERS, Check.LINE_METRICS, Check.SANITIZER}, id="ornaments"),
    ],
)
def test_a_face_takes_the_checks_its_drawing_can_pass(face: Face | OrnamentFace, left_out: set[Check]) -> None:
    """Rings composite no solid join, letters drawn in dots or leaning lose the original's dot shapes, and ornaments hold no letters."""
    assert set(Check) - set(Check.of(face)) == left_out


def test_an_ornament_set_is_held_to_its_own_characters_and_its_originals_line(corpus: Corpus) -> None:
    """A set drawn as its original passes, and one with a Cyrillic letter and art past its Windows metrics is found for each."""
    face = OrnamentFace(family="Flora", style="Regular")
    good = draw_ttf({"uniE000": (500, ((0, -200, 400, 700),))})
    bad = draw_ttf({"uniE000": (500, ((0, -400, 400, 950),)), "uni0410": (500, ((0, 0, 400, 700),))})
    font = CompiledFont(data=good)
    assert not settled(checked(font, face, original=font, corpus=corpus))
    assert {(finding.check, finding.subject) for finding in settled(checked(CompiledFont(data=bad), face, original=font, corpus=corpus))} == {
        (Check.CHARACTERS, "U+0410"),
        (Check.LINE_METRICS, "win ascent at uniE000"),
        (Check.LINE_METRICS, "win descent at uniE000"),
    }


def test_the_sanitizer_refuses_a_font_with_a_broken_table(corpus: Corpus) -> None:
    """The OpenType Sanitizer accepts a probe font and refuses it cut off inside its last table."""
    data = draw_ttf({"a": (500, ((0, 0, 400, 700),))})
    assert not _found(Check.SANITIZER, data, corpus)
    assert _subjects(_found(Check.SANITIZER, data[:-64], corpus)) == ("font",)
