"""Characters composed from a face's own glyphs, the madda seated over an alef stem, and the lookups that reach Persian forms and required ligatures."""

from collections.abc import Callable
import copy

from rasm.fonts.builds import Build, Step
from rasm.fonts.corpora import Corpus
from rasm.fonts.faces import Effect, Face
from rasm.fonts.scripts.languages import Coverage, Language, PERSIAN
from rasm.fonts.sources.glyphs import Role, Source
from rasm.fonts.sources.lookups import Substitution
from rasm.fonts.sources.outlines import Box
from rasm.testing.fonts import draw_ttf
from rasm.testing.outcomes import settled

# --- [VALUES] ---------------------------------------------------------------------------

NASKH = Face(family="Probe", style="Regular", coverage=Coverage(texts=Corpus(prose=frozendict(fa=()))))

# --- [TESTS] ----------------------------------------------------------------------------


def test_derives_the_six_signs_persian_dimensions_need(stepped: Callable[[Face, bytes, Step], Source], outers: Callable[[Source, str], tuple[tuple[float, float], ...]]) -> None:
    """Plus-minus, almost-equal, not-equal, section, prime, and double prime come from the face's own glyphs, plus-minus centred on the plus."""
    glyphs = {
        "plus": (600, ((260, 100, 340, 500), (100, 260, 500, 340))),
        "minus": (600, ((100, 260, 500, 340),)),
        "asciitilde": (600, ((100, 280, 500, 340),)),
        "equal": (600, ((100, 200, 500, 260), (100, 340, 500, 400))),
        "slash": (400, ((150, -100, 250, 700),)),
        "S": (500, ((100, 0, 400, 80), (100, 0, 180, 350), (100, 310, 400, 390), (320, 310, 400, 700), (100, 620, 400, 700))),
        "quotesingle": (200, ((70, 500, 130, 700),)),
    }
    source = stepped(NASKH, draw_ttf(glyphs), Step.CHARACTERS)
    assert {0x00B1, 0x00A7, 0x2032, 0x2033, 0x2248, 0x2260} <= source.encoded.keys()
    plus, plusminus = (source.bounds(source.encoded[code]) for code in (0x002B, 0x00B1))
    assert plus is not None
    assert plusminus is not None
    assert abs(plus.middle[1] - plusminus.middle[1]) <= 1
    assert len(outers(source, source.encoded[0x2033])) == 2


def test_seats_a_strayed_madda_over_the_alef(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """A madda drawn right of the alef, over the letter after it, is centred on the stem."""
    glyphs = {"uni0627": (300, ((100, 0, 160, 700),)), "uni0622": (600, ((100, 0, 160, 700), (300, 760, 500, 800)))}
    source = stepped(copy.replace(NASKH, effects=(Effect.DOT_MATRIX,)), draw_ttf(glyphs), Step.CHARACTERS)
    stem, mark = sorted(filter(None, (piece.bounds for piece in source.drawn("uni0622").outline.pieces)), key=lambda box: box.ymin)
    assert (stem.xmin, stem.xmax) == (100.0, 160.0)
    assert (mark.ymin, mark.ymax) == (760.0, 800.0)
    assert stem.xmin <= mark.middle[0] <= stem.xmax


def test_keeps_a_final_alef_madda_over_its_stem(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """A final alef's madda over its stem stays, the stem read at its top, not across the joining stroke, as Pahna's `ـآ` keeps its madda apart."""
    glyphs = {"uni0627": (300, ((100, 0, 160, 700),)), "uni0622": (300, ((100, 0, 160, 700), (60, 760, 200, 800))), "uni0622.fina": (600, ((100, 0, 160, 700), (160, 0, 600, 60), (60, 760, 200, 800)))}
    source = stepped(NASKH, draw_ttf(glyphs), Step.CHARACTERS)
    assert len(source.drawn("uni0622.fina").outline.pieces) == 2
    assert source.bounds("uni0622.fina") == Box(60.0, 0.0, 600.0, 800.0)


def test_copies_joining_group_body_composes_nfd_and_blanks_controls(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """Missing positional forms inherit their joining group's dotless body, canonical decompositions build component glyphs, and format controls sit blank at zero advance."""
    glyphs = {
        "uni0627": (300, ((100, 0, 160, 700),)),
        "uni0628": (600, ((0, 0, 600, 150), (265, -200, 335, -130))),
        "uni062A": (600, ((0, 0, 600, 150), (200, 250, 270, 320), (330, 250, 400, 320))),
        "uni062A.init": (500, ((0, 0, 500, 150), (200, 250, 270, 320), (330, 250, 400, 320))),
        "uni0654": (0, ((-40, 0, 40, 80),)),
    }
    source = stepped(NASKH, draw_ttf(glyphs), Step.CHARACTERS)
    assert "uni0628.init" in source.named
    assert len(source.drawn("uni0628.init").outline.pieces) == 1
    assert tuple(part.name for part in source.named["uni0623"].components) == ("uni0627", "uni0654")
    assert all(source.named[key].role is Role.CONTROL and source.named[key].advance == 0.0 and not source.named[key].outline for key in ("uni200C", "uni200D"))


def test_scopes_farsi_locl_and_promotes_required_lam_alef_to_rlig(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """Language alternates emit under `locl` scoped to `("arab", "FAR ")`, and lam-alef ligatures promote out of `liga` into `rlig` while optional ligatures stay in `liga`."""
    glyphs = {
        "uni0627": (300, ((100, 0, 200, 700),)),
        "uni0628": (500, ((0, 0, 500, 150),)),
        "uni0643": (500, ((0, 0, 500, 600),)),
        "uni06A9": (500, ((0, 0, 500, 500),)),
        "uni0644": (300, ((100, 0, 200, 700),)),
        "uni0644_uni0627": (500, ((0, 0, 500, 700),)),
        "uni0628_uni0627": (600, ((0, 0, 600, 700),)),
    }
    source = stepped(NASKH, draw_ttf(glyphs, features="feature liga { sub uni0644 uni0627 by uni0644_uni0627; sub uni0628 uni0627 by uni0628_uni0627; } liga;"), Step.CHARACTERS)
    held = {tag: lookup for lookup in source.lookups if isinstance(lookup, Substitution) for tag in lookup.features}
    assert held["locl"].features["locl"] == frozendict({("arab", "FAR "): False})
    assert held["locl"].rules["uni0643",] == ("uni06A9",)
    assert held["rlig"].rules == {("uni0644", "uni0627"): ("uni0644_uni0627",)}
    assert held["liga"].rules == {("uni0628", "uni0627"): ("uni0628_uni0627",)}


def test_a_persian_face_sets_the_persian_form_of_an_arabic_letter_and_asks_for_no_quranic_sign(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """A face covering Persian alone shapes an Arabic kaf as the Persian one in Persian text and as itself elsewhere, and requires no end of ayah."""
    face = copy.replace(NASKH, coverage=copy.replace(NASKH.coverage, languages=(PERSIAN,)))
    data = draw_ttf({
        "uni0627": (300, ((100, 0, 200, 700),)),
        **dict.fromkeys(("uni0643", "uni0643.init"), (500, ((0, 0, 500, 600),))),
        **dict.fromkeys(("uni06A9", "uni06A9.init"), (520, ((0, 0, 500, 500),))),
    })
    font = settled(Build.of(stepped(face, data, Step.CHARACTERS))).font
    assert [font.shaped("\u0643", language=language).names for language in ("fa", "ar", None)] == [("uni06A9",), ("uni0643",), ("uni0643",)]
    assert 0x06DD not in face.coverage.required
    assert 0x06DD in Coverage().required


def test_a_language_keeps_its_letters_and_the_forms_the_original_draws_for_it(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """An Urdu tteh is left out of a Persian face and kept once a language needs it, its presentation form with it, and the Urdu four an original sets by `locl` still shapes in Urdu alone."""
    urdu = Language(system="URD ", required=frozenset({0x0679}), zero=0x06F0)
    face = copy.replace(NASKH, coverage=copy.replace(NASKH.coverage, languages=(PERSIAN, urdu)))
    assert (NASKH.coverage.exclusion(0x0679) is None, NASKH.coverage.exclusion(0xFB66) is None) == (False, False)
    rect = ((50, 0, 350, 400),)
    data = draw_ttf(
        {"uni0627": (300, ((100, 0, 200, 700),)), "uni0679": (500, rect), "uni06F4": (400, rect), "uni06F4.urdu": (420, rect)},
        features="languagesystem DFLT dflt;\nlanguagesystem arab dflt;\nlanguagesystem arab URD;\nfeature locl { script arab; language URD; sub uni06F4 by uni06F4.urdu; } locl;",
    )
    font = settled(Build.of(stepped(face, data, Step.CHARACTERS))).font
    assert {0x0679, 0xFB66} <= font.encoded.keys()
    assert [font.shaped("\u06f4", language=language).width for language in ("ur", "fa")] == [420.0, 400.0]


def test_a_drawn_seven_stays_unless_a_language_redraws_it(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """A Persian seven 400 units tall stays as its designer drew it, and is the eight turned, 600 units tall, where the language asks for that or the original has none."""
    eight = {"uni06F8": (400, ((100, 0, 300, 600),))}
    data, lacking = (draw_ttf(eight | seven) for seven in ({"uni06F7": (400, ((50, 0, 350, 400),))}, {}))
    turning = copy.replace(PERSIAN, composites=tuple(copy.replace(sign, redrawn=True) for sign in PERSIAN.composites if sign.code == 0x06F7))
    redrawing = copy.replace(NASKH, coverage=copy.replace(NASKH.coverage, languages=(turning,)))
    heights = [box.height for face, held in ((NASKH, data), (redrawing, data), (NASKH, lacking)) if (box := stepped(face, held, Step.CHARACTERS).bounds("uni06F7"))]
    assert heights == [400.0, 600.0, 600.0]
