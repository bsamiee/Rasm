"""Characters composed from a face's own glyphs, the madda seated over an alef stem, and the lookups that reach Persian forms and required ligatures."""

from collections.abc import Callable
import functools

from rasm.testing.fonts import draw_ttf
from rasm.testing.outcomes import settled
from rasm.typography.builds import compiled, Step
from rasm.typography.corpora import Corpus
from rasm.typography.faces import Effect, Face
from rasm.typography.scripts.coverage import Coverage
from rasm.typography.scripts.persian import PERSIAN
from rasm.typography.sources.glyphs import Role, Source
from rasm.typography.sources.lookups import LigatureSubstitution, SingleSubstitution
from rasm.typography.sources.outlines import Box

# --- [VALUES] ---------------------------------------------------------------------------

NASKH = Face(family="Probe", style="Regular")

# --- [TESTS] ----------------------------------------------------------------------------


def test_derives_the_six_signs_persian_dimensions_need(stepped: functools.partial[Source], outers: Callable[[Source, str], tuple[tuple[float, float], ...]]) -> None:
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


def test_seats_a_strayed_madda_over_the_alef(stepped: functools.partial[Source]) -> None:
    """A madda drawn right of the alef, over the letter after it, is centred on the stem."""
    glyphs = {"uni0627": (300, ((100, 0, 160, 700),)), "uni0622": (600, ((100, 0, 160, 700), (300, 760, 500, 800)))}
    source = stepped(Face(family="Probe", style="Regular", effects=(Effect.DOT_MATRIX,)), draw_ttf(glyphs), Step.CHARACTERS)
    stem, mark = sorted(filter(None, (piece.bounds for piece in source.drawn("uni0622").outline.pieces)), key=lambda box: box.ymin)
    assert (stem.xmin, stem.xmax) == (100.0, 160.0)
    assert (mark.ymin, mark.ymax) == (760.0, 800.0)
    assert stem.xmin <= mark.middle[0] <= stem.xmax


def test_keeps_a_final_alef_madda_over_its_stem(stepped: functools.partial[Source]) -> None:
    """A final alef's madda over its stem stays, the stem read at its top, not across the joining stroke, as Pahna's `ـآ` keeps its madda apart."""
    glyphs = {"uni0627": (300, ((100, 0, 160, 700),)), "uni0622": (300, ((100, 0, 160, 700), (60, 760, 200, 800))), "uni0622.fina": (600, ((100, 0, 160, 700), (160, 0, 600, 60), (60, 760, 200, 800)))}
    source = stepped(NASKH, draw_ttf(glyphs), Step.CHARACTERS)
    assert len(source.drawn("uni0622.fina").outline.pieces) == 2
    assert source.bounds("uni0622.fina") == Box(60.0, 0.0, 600.0, 800.0)


def test_copies_joining_group_body_composes_nfd_and_blanks_controls(stepped: functools.partial[Source]) -> None:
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


def test_scopes_farsi_locl_and_promotes_required_lam_alef_to_rlig(stepped: functools.partial[Source]) -> None:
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
    locl = next(lookup for lookup in source.lookups if isinstance(lookup, SingleSubstitution) and "locl" in lookup.features)
    assert locl.features["locl"] == frozendict({("arab", "FAR "): False})
    assert locl.mapping["uni0643"] == "uni06A9"
    ligs = tuple(lookup for lookup in source.lookups if isinstance(lookup, LigatureSubstitution))
    assert any("rlig" in lookup.features and (("uni0644", "uni0627"), "uni0644_uni0627") in lookup.rules for lookup in ligs)
    assert any("liga" in lookup.features and (("uni0628", "uni0627"), "uni0628_uni0627") in lookup.rules for lookup in ligs)


def test_a_persian_face_sets_the_persian_form_of_an_arabic_letter_and_asks_for_no_quranic_sign(stepped: functools.partial[Source], corpus: Corpus) -> None:
    """A face covering Persian alone shapes an Arabic kaf as the Persian one in Persian text and as itself elsewhere, and requires no end of ayah."""
    face = Face(family="Probe", style="Regular", coverage=Coverage(languages=(PERSIAN,)))
    data = draw_ttf({
        "uni0627": (300, ((100, 0, 200, 700),)),
        **dict.fromkeys(("uni0643", "uni0643.init"), (500, ((0, 0, 500, 600),))),
        **dict.fromkeys(("uni06A9", "uni06A9.init"), (520, ((0, 0, 500, 500),))),
    })
    font = settled(compiled(stepped(face, data, Step.CHARACTERS), corpus=corpus)).font
    assert [font.shaped("\u0643", language=language).names for language in ("fa", "ar", None)] == [("uni06A9",), ("uni0643",), ("uni0643",)]
    assert 0x06DD not in face.coverage.required
    assert 0x06DD in Coverage().required
