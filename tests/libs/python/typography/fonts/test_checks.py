"""What each check finds in a font drawn to miss it, what it leaves alone beside that, the shaping a person approved, and which checks a face takes."""

from collections.abc import Callable
import copy
from functools import partial
from pathlib import Path

import msgspec
import pytest

from rasm.fonts.checks import Check, checked, Finding, ShapingTests
from rasm.fonts.corpora import Corpus
from rasm.fonts.faces import Effect, Face, OrnamentFace, Proportions
from rasm.fonts.opentype import OpenTypeFont
from rasm.fonts.scripts.languages import Coverage
from rasm.records.faults import Reason
from rasm.testing.fonts import draw_ttf
from rasm.testing.outcomes import refused, settled

# --- [VALUES] ---------------------------------------------------------------------------

NASKH = Face(family="Probe", style="Regular")
BEH = {"uni0628": (600, ((0, 0, 600, 150), (265, -200, 335, -130)))}

# --- [OPERATIONS] -----------------------------------------------------------------------


def _found(
    check: Check, data: bytes, corpus: Corpus | None = None, /, *, face: Face | OrnamentFace = NASKH, original: bytes | None = None, family: tuple[bytes, ...] = (), shapers: tuple[str, ...] = ("ot",)
) -> tuple[Finding, ...]:
    """Runs one check on a font with the face's own texts replaced, its own original where none is given."""
    font, *others = (OpenTypeFont(data=held) for held in (data, *family))
    texted = msgspec.structs.replace(face, coverage=copy.replace(face.coverage, texts=corpus or Corpus()))
    return settled(checked(font, texted, original=font if original is None else OpenTypeFont(data=original), family=others, checks=(check,), shapers=shapers))


def _places(findings: tuple[Finding, ...], /) -> tuple[tuple[str, str | None], ...]:
    return tuple((finding.subject, finding.text) for finding in findings)


def _subjects(findings: tuple[Finding, ...], /) -> tuple[str, ...]:
    return tuple(finding.subject for finding in findings)


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def program(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Callable[[str], None]:
    """Installs a case's script as the only `fontspector` on `PATH`."""
    path = tmp_path / "fontspector"
    monkeypatch.setenv("PATH", str(tmp_path))

    def install(body: str, /) -> None:
        path.write_text(f"#!/bin/sh\n{body}\n", encoding="utf-8")
        path.chmod(0o755)

    return install


# --- [TESTS] ----------------------------------------------------------------------------

# --- [TEXT]


def test_missing_glyphs_are_named_under_every_language_and_an_absent_shaper_is_its_own_finding() -> None:
    """A line the font draws passes, a letter it lacks is named under Persian and the default language, and a shaper HarfBuzz was built without is named."""
    data = draw_ttf({"a": (400, ((0, 0, 350, 500),))})
    drawn, lacking = (Corpus(prose=frozendict(fa=(line,))) for line in ("a", "ab"))
    assert not _found(Check.MISSING_GLYPHS, data, drawn)
    assert _places(_found(Check.MISSING_GLYPHS, data, lacking)) == (("U+0062 under ot fa", "ab"), ("U+0062 under ot dflt", "ab"))
    (unavailable,) = _found(Check.MISSING_GLYPHS, data, drawn, shapers=("absent",))
    assert (unavailable.subject, unavailable.bound) == ("absent", "available shaper")


def test_characters_finds_a_missing_letter_and_one_outside_the_coverage() -> None:
    """A required alef the font lacks is found, as are a Cyrillic and a Chinese character no kept block holds, while Latin and an excluded Private Use character pass."""
    data = draw_ttf(dict.fromkeys(("uni0628", "A", "uniE000", "uni4E00", "uni0410"), (500, ((0, 0, 400, 100),))))
    face = copy.replace(NASKH, coverage=Coverage(languages=(), characters=frozenset({0x0627, 0x0628})))
    assert [(finding.subject, finding.measured) for finding in _found(Check.CHARACTERS, data, face=face)] == [("U+0627", "unmapped"), ("U+0410", "mapped"), ("U+4E00", "mapped")]


def test_approved_shaping_names_the_word_that_changed_and_a_forbidden_glyph() -> None:
    """A font nobody approved is told so. Approved tests read back from their JSON, malformed JSON is refused, and a font is found by the one word whose advance changed, with the glyphs of both, and by the missing glyph a letter it lacks shapes to."""
    refused(ShapingTests.decoded(b"{bad"), Reason.INVALID)
    glyphs = {"space": (200, ()), "a": (400, ((0, 0, 350, 500),)), "b": (450, ((0, 0, 400, 500),))}
    base, altered, missing = (OpenTypeFont(data=draw_ttf(held)) for held in (glyphs, glyphs | {"b": (500, glyphs["b"][1])}, {name: glyphs[name] for name in ("space", "a")}))
    approved = ShapingTests.of(base, Corpus(prose=frozendict(fa=("aa ab",))))
    assert approved.encoded.endswith(b"\n")
    assert settled(ShapingTests.decoded(approved.encoded)) == approved

    def found(font: OpenTypeFont, tests: ShapingTests | None, /) -> tuple[Finding, ...]:
        return settled(checked(font, NASKH, original=base, approved=tests, checks=(Check.SHAPING,)))

    finding = partial(Finding, check=Check.SHAPING)
    assert found(base, None) == (finding(subject="every text", measured="unapproved", bound="approved"),)
    assert not found(base, approved)
    assert found(altered, approved) == tuple(finding(subject=f"ab under {language}", measured="a=3+400|b=4+500", bound="a=3+400|b=4+450", text="aa ab") for language in ("fa", "dflt"))
    assert found(missing, approved).count(finding(subject=".notdef", measured="shaped", bound="forbidden", text="aa ab")) == 2


# --- [LETTERS]


def test_marks_and_dots_are_read_on_every_form_of_a_letter() -> None:
    """A damma 100 units over a fatha is found on all four forms of beh, and a medial beh without its dot on that form alone, as joiners that open a form merge into its cluster."""
    forms = ("uni0628", "uni0628.init", "uni0628.medi", "uni0628.fina")
    glyphs = dict.fromkeys(forms, BEH["uni0628"]) | dict.fromkeys(("uni064E", "uni064F"), (0, ((-40, 0, 40, 50),))) | {"uni200D": (0, ())}
    active = Corpus(letters=(0x0628,), vowels=("\u064e", "\u064f"))

    def spread(height: int, /) -> tuple[Finding, ...]:
        features = (
            f"@BEH = [{' '.join(forms)}];\nmarkClass uni064E <anchor 0 0> @A;\nmarkClass uni064F <anchor 0 0> @B;\n"
            f"feature mark {{ pos base @BEH <anchor 300 250> mark @A <anchor 300 {height}> mark @B; }} mark;\n"
            "table GDEF { GlyphClassDef @BEH, , [uni064E uni064F], ; } GDEF;"
        )
        return _found(Check.MARK_LINE, draw_ttf(glyphs, features=features), active)

    assert not spread(260)
    assert [(item.subject, item.measured) for item in spread(350)] == [(form, 100) for form in forms]

    lost_medi_dot = glyphs | {"uni0628.medi": (600, ((0, 0, 600, 150),))}
    assert _subjects(_found(Check.DOTS, draw_ttf(lost_medi_dot), active, original=draw_ttf(glyphs))) == ("uni0628.medi",)


@pytest.mark.parametrize(
    "corner,subjects",
    [pytest.param((500, 600), (), id="whole"), pytest.param((500, 150), ("uni0644_uni0627 area",), id="thin"), pytest.param((100, 600), ("uni0644_uni0627 area", "uni0644_uni0627 span"), id="narrow")],
)
def test_a_ligature_fills_its_letters_area_and_its_advance(corner: tuple[int, int], subjects: tuple[str, ...]) -> None:
    """A ligature drawn at a third of its two letters' area is found, and one narrower than half its advance is found for that as well."""
    letters, features = dict.fromkeys(("uni0644", "uni0627"), (300, ((0, 0, 200, 600),))), "feature rlig { sub uni0644 uni0627 by uni0644_uni0627; } rlig;"
    data = draw_ttf(letters | {"uni0644_uni0627": (600, ((0, 0, *corner),))}, features=features)
    assert _subjects(_found(Check.LIGATURES, data)) == subjects


def test_kerning_two_joined_letters_apart_is_found() -> None:
    """A pair joined without kerning passes, and one `kern` moves by 60 of 1000 units is found with that distance."""
    glyphs = {"uni0628": (500, ((0, 0, 500, 150),)), "uni0628.init": (500, ((0, 0, 500, 150),)), "uni0627": (300, ((100, 0, 200, 700),)), "uni0627.fina": (300, ((100, 0, 300, 700),))}
    kerned_fea = "feature kern { pos uni0628.init <-60 0 -60 0> uni0627.fina <0 0 0 0>; } kern;"
    active = Corpus(words=("با",))
    assert not _found(Check.JOIN_KERNING, draw_ttf(glyphs), active)
    (finding,) = _found(Check.JOIN_KERNING, draw_ttf(glyphs, features=kerned_fea), active)
    assert (abs(float(finding.measured)), finding.text) == (60.0, "با")


def test_a_tail_under_the_next_part_is_found() -> None:
    """A returning yeh drawn under the next part is found with the 30 of 1000 units it has to keep, the collision across ZWNJ no published checker reports."""
    glyphs = {"uni06CC": (400, ((-300, -100, 400, 100),)), "uni062E": (400, ((0, 0, 400, 300),))}
    (finding,) = _found(Check.LETTER_CLEARANCE, draw_ttf(glyphs), Corpus(zwnj=("یخ",)))
    assert (finding.subject, finding.text, finding.bound) == ("uni062E uni06CC", "یخ", 30.0)
    assert str(finding).startswith("letter_clearance uni062E uni06CC in یخ: -")


def test_mark_side_finds_a_kasra_over_the_baseline() -> None:
    """A kasra seated above the baseline, as Mansub's original seats it on `لا`."""
    glyphs = {"uni0628": (600, ((0, 0, 600, 150),)), "uni0650": (0, ((-50, 0, 50, 50),))}
    features = "markClass uni0650 <anchor 0 0> @BELOW;\nfeature mark { pos base uni0628 <anchor 300 100> mark @BELOW; } mark;\ntable GDEF { GlyphClassDef [uni0628], , [uni0650], ; } GDEF;"
    (finding,) = _found(Check.MARK_SIDE, draw_ttf(glyphs, features=features), Corpus(ligatures=("بِ",)))
    assert (finding.subject, finding.text, finding.measured) == ("uni0650", "بِ", 150.0)


@pytest.mark.parametrize("stroke,found", [((-11, 0, 100, 150), ()), ((-11, 200, 100, 350), (("uni0627.fina uni0628.init", "با"),))])
def test_mark_clearance_reads_a_stencil_stroke_at_a_join_as_body(stroke: tuple[int, int, int, int], found: tuple[tuple[str, str], ...]) -> None:
    """A piece of dot size crossing the baseline at its joining edge is a stencil face's joining stroke and overlaps its neighbour by the join, one above the baseline a loose piece colliding with it."""
    glyphs = {
        "uni0628": (600, ((0, 0, 600, 150), (265, -200, 335, -130))),
        "uni0628.init": (600, ((120, 0, 600, 150), stroke, (300, -200, 370, -130))),
        "uni0627": (200, ((50, 0, 150, 700),)),
        "uni0627.fina": (200, ((50, 0, 200, 700),)),
    }
    assert _places(_found(Check.MARK_CLEARANCE, draw_ttf(glyphs), Corpus(words=("با",)))) == found


@pytest.mark.parametrize("reach,found", [pytest.param(12, (), id="overlap-at-floor"), pytest.param(11, (("a b at 12 ppem", "ab"),), id="overlap-under-floor")])
def test_a_join_overlapping_by_the_least_reach_composites_at_or_above_the_band_floor(reach: int, found: tuple[tuple[str, str], ...]) -> None:
    """Two glyphs overlapping by twice the reach about the middle of a 12 ppem pixel composite at the 0.87 band floor from 12 units each, the overlap `(1 - 2 * sqrt(1 - 0.87)) / 24` em rounded up, and under it from 11."""
    glyphs = {"a": (542, ((0, 0, 542 + reach, 833),)), "b": (500, ((-reach, 0, 500, 833),))}
    face = copy.replace(NASKH, proportions=Proportions(join_density=(0.87, 1.58), join_sizes=(12,)))
    assert _places(_found(Check.JOINS, draw_ttf(glyphs), Corpus(joins=("ab",)), face=face)) == found


@pytest.mark.parametrize("tail,dots,found", [((100, 850, 160, 871), 2, ()), ((100, 850, 161, 870), 1, ("uni062A",))])
def test_a_piece_at_the_size_of_a_fragment_is_the_same_piece_and_a_lost_dot_is_found(tail: tuple[int, int, int, int], dots: int, found: tuple[str, ...]) -> None:
    """A wasla tail at a quarter nuqta in the original and just over it in the build is the same piece, as on Sorb's `ٱ`, and a teh drawn with one dot loses one."""
    stem, head, teh = (100, 0, 160, 700), (60, 760, 260, 820), ((0, 0, 600, 150), (200, 250, 270, 320), (330, 250, 400, 320))
    original = draw_ttf(BEH | {"uni062A": (600, teh), "uni0671": (300, (stem, head, (100, 850, 161, 870)))})
    built = draw_ttf(BEH | {"uni062A": (600, teh[: 1 + dots]), "uni0671": (300, (stem, head, tail))})
    assert _subjects(_found(Check.DOTS, built, Corpus(letters=(0x0628, 0x062A, 0x0671)), original=original)) == found


# --- [FONT]


def test_two_alike_digits_of_one_language_are_found_and_shared_ones_across_languages_pass() -> None:
    """A Persian zero drawn as the Arabic one passes, as the two languages share it, and a Persian one drawn as the Persian zero is found."""
    zero, one = (400, ((50, 0, 350, 400),)), (400, ((150, 0, 250, 600),))
    assert not _found(Check.DIGITS, draw_ttf({"uni06F0": zero, "uni06F1": one, "uni0660": zero}))
    (finding,) = _found(Check.DIGITS, draw_ttf({"uni06F0": zero, "uni06F1": zero}))
    assert (finding.subject, finding.bound) == ("uni06F0 uni06F1", 0.9)
    assert finding.measured == pytest.approx(1.0)


def test_the_line_stays_in_its_band_and_the_windows_metrics_cover_every_glyph() -> None:
    """A 1.1 em line passes a band around it and misses one from 1.5, and a glyph drawn past the ascent of 800 and the descent of 300 is found on both sides."""
    banded, loose = (copy.replace(NASKH, proportions=Proportions(line_height=height)) for height in ((1.0, 1.2), (1.5, 2.0)))
    assert not _found(Check.LINE_METRICS, draw_ttf({"a": (500, ((0, -200, 400, 700),))}), face=banded)
    found = _found(Check.LINE_METRICS, draw_ttf({"a": (500, ((0, -400, 400, 950),))}), face=loose)
    assert [(finding.subject, finding.measured, finding.bound) for finding in found] == [("line height", 1100, 1500.0), ("win ascent of a", 800, 950.0), ("win descent of a", 300, 400.0)]


def test_an_ornament_set_is_held_to_its_characters_and_its_originals_line() -> None:
    """A set drawn as its original passes, and one without a character it needs, its art past its Windows metrics on both sides, is found for each."""
    flora, held = OrnamentFace(family="Flora", style="Regular"), (Check.CHARACTERS, Check.LINE_METRICS)
    whole, lacking = (copy.replace(flora, coverage=copy.replace(flora.coverage, characters=frozenset(codes))) for codes in ((0xE000,), (0xE000, 0xE001)))
    font, strayed = (OpenTypeFont(data=draw_ttf({"uniE000": (500, (art,))})) for art in ((0, -200, 400, 700), (0, -400, 400, 950)))
    assert not settled(checked(font, whole, original=font, checks=held))
    assert [(finding.check, finding.subject) for finding in settled(checked(strayed, lacking, original=font, checks=held))] == [
        (Check.CHARACTERS, "U+E001"),
        (Check.LINE_METRICS, "win ascent of uniE000"),
        (Check.LINE_METRICS, "win descent of uniE000"),
    ]


@pytest.mark.parametrize(
    "face, left_out",
    [
        pytest.param(NASKH, set(), id="plain-naskh"),
        pytest.param(copy.replace(NASKH, effects=(Effect.OUTLINE,)), {Check.JOINS, Check.DOTS}, id="outline-composites-no-solid-join"),
        pytest.param(copy.replace(NASKH, effects=(Effect.DOT_MATRIX,)), {Check.DOTS}, id="dot-matrix-loses-dot-shapes"),
        pytest.param(copy.replace(NASKH, style="Italic", italic_angle=10.0), {Check.DOTS}, id="slant-loses-dot-shapes"),
        pytest.param(OrnamentFace(family="Flora", style="Regular"), set(Check) - {Check.CHARACTERS, Check.LINE_METRICS, Check.SANITIZER, Check.FONTSPECTOR}, id="ornaments-hold-no-letters"),
    ],
)
def test_a_face_takes_the_checks_its_drawing_can_pass(face: Face | OrnamentFace, left_out: set[Check]) -> None:
    """Letters drawn as rings composite no solid join, letters drawn in dots or leaning lose the original's dot shapes, and ornaments hold no letters."""
    assert Check.of(face) == tuple(check for check in Check if check not in left_out)


# --- [FONTSPECTOR]


def test_a_font_answers_for_its_own_failures_and_its_familys(program: Callable[[str], None]) -> None:
    """Failures on a font and on the folder of its family are found with what Fontspector says of them, warnings and the failures of another file are not, and an ornament set may draw every tile at one advance."""
    program(
        'failed=\'"subresults":[{"severity":"FAIL","code":"bad","message":"why"}]\'; printf \'{"results":{'
        '"%s":{"Universal":[{"check_id":"stranger",%s}]},'
        '"%s":{"Universal":[{"check_id":"own",%s},{"check_id":"mild","subresults":[{"severity":"WARN"}]}],"OpenType":[{"check_id":"opentype/monospace",%s}]},'
        '"%s":{"Universal":[{"check_id":"family",%s}]}}}\' "$5" "$failed" "$6" "$failed" "$failed" "${5%/*}" "$failed"'
    )
    regular, bold = (draw_ttf({"a": (500, ((0, 0, 400, 700),))}, style=style) for style in ("Regular", "Bold"))
    assert [(finding.subject, finding.measured) for finding in _found(Check.FONTSPECTOR, regular, family=(bold,))] == [
        ("own", "FAIL bad why"),
        ("opentype/monospace", "FAIL bad why"),
        ("family", "FAIL bad why"),
    ]
    assert _subjects(_found(Check.FONTSPECTOR, regular, face=OrnamentFace(family="Flora", style="Regular"), family=(bold,))) == ("own", "family")


def test_a_truncated_report_is_a_finding(program: Callable[[str], None]) -> None:
    """A fontspector printing a report cut off mid-record is found as a report nobody could read."""
    program('printf \'{"results": {"/x": {"Universal": [{"check_id": "a", "subres\'')
    assert _subjects(_found(Check.FONTSPECTOR, draw_ttf({"a": (500, ((0, 0, 400, 700),))}))) == ("report",)


def test_the_installed_fontspector_report_decodes_for_every_face() -> None:
    """The installed program's report on a Regular and a Bold finds each without a space in its own file, and their lines apart in the folder they share."""
    regular, bold = (draw_ttf({"A": (600, (((100, 0), (300, 700), (500, 0)),))}, style=style, ascent=ascent, descent=-200) for style, ascent in (("Regular", 800), ("Bold", 900)))
    for font, other in ((regular, bold), (bold, regular)):
        assert {"whitespace_glyphs", "family/vertical_metrics"} <= {*_subjects(_found(Check.FONTSPECTOR, font, family=(other,)))}
