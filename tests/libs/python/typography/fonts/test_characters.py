"""Characters composed from a face's own glyphs, the madda seated over an alef stem, and the forms each language reads."""

from collections.abc import Callable
import copy

from rasm.fonts.builds import Build, Step
from rasm.fonts.corpora import Corpus
from rasm.fonts.faces import Face
from rasm.fonts.scripts.languages import Coverage, Language, PERSIAN
from rasm.fonts.sources.glyphs import Source
from rasm.fonts.sources.outlines import Box
from rasm.testing.fonts import draw_ttf
from rasm.testing.outcomes import settled

# --- [VALUES] ---------------------------------------------------------------------------

NASKH = Face(family="Probe", style="Regular", coverage=Coverage(texts=Corpus(prose=frozendict(fa=()))))

# --- [TESTS] ----------------------------------------------------------------------------

# --- [SIGNS]


def test_the_signs_persian_dimensions_need_are_drawn_from_the_faces_own(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """Section, plus-minus, prime, double prime, almost-equal and not-equal come from a face that draws none of them, the double prime as two strokes."""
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
    assert source.encoded.keys() >= {0x00A7, 0x00B1, 0x2032, 0x2033, 0x2248, 0x2260}
    assert len(source.drawn(source.encoded[0x2033]).outline.pieces) == 2


def test_a_strayed_madda_is_centered_on_the_top_of_its_alef(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """A madda drawn over the letter after the alef moves over the stem, while a final alef's over its own stem stays, the stem read at its top and not across the joining stroke, as Pahna's `ـآ` keeps its madda apart."""
    stem, kept = (100, 0, 160, 700), (60, 760, 200, 800)
    glyphs = {"uni0627": (300, (stem,)), "uni0622": (600, (stem, (300, 760, 500, 800))), "uni0622.fina": (600, (stem, (160, 0, 600, 60), kept))}
    source = stepped(NASKH, draw_ttf(glyphs), Step.CHARACTERS)
    assert [source.bounds(name) for name in ("uni0622", "uni0622.fina")] == [Box(30.0, 0.0, 230.0, 800.0), Box(60.0, 0.0, 600.0, 800.0)]
    assert len(source.drawn("uni0622.fina").outline.pieces) == 2


def test_a_drawn_seven_stays_unless_a_language_redraws_it(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """A Persian seven 400 units tall stays as its designer drew it, and is the eight turned, 600 units tall, where the language asks for that or the original has none."""
    eight = {"uni06F8": (400, ((100, 0, 300, 600),))}
    data, lacking = (draw_ttf(eight | seven) for seven in ({"uni06F7": (400, ((50, 0, 350, 400),))}, {}))
    turning = copy.replace(PERSIAN, composites=tuple(copy.replace(sign, redrawn=True) for sign in PERSIAN.composites if sign.code == 0x06F7))
    redrawing = copy.replace(NASKH, coverage=copy.replace(NASKH.coverage, languages=(turning,)))
    heights = [box.height for face, held in ((NASKH, data), (redrawing, data), (NASKH, lacking)) if (box := stepped(face, held, Step.CHARACTERS).bounds("uni06F7"))]
    assert heights == [400.0, 600.0, 600.0]


def test_letters_compose_by_their_decomposition_and_joiners_stay_blank(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """An alef with a hamza is its alef and the hamza mark, and the joiners a face lacks draw nothing at no advance."""
    source = stepped(NASKH, draw_ttf({"uni0627": (300, ((100, 0, 160, 700),)), "uni0654": (0, ((-40, 0, 40, 80),))}), Step.CHARACTERS)
    assert [part.name for part in source.named["uni0623"].components] == ["uni0627", "uni0654"]
    assert all(source.named[key].advance == 0.0 and not source.drawn(key).outline for key in ("uni200C", "uni200D"))


# --- [LANGUAGES]


def test_a_lam_alef_joins_where_optional_ligatures_are_off(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """An original's `liga` rule for `لا`, which Arabic never sets apart, holds in text that turns optional ligatures off, as letter-spaced text does, and its rule for `با` does not."""
    glyphs = {
        **dict.fromkeys(("uni0627", "uni0644"), (300, ((100, 0, 200, 700),))),
        "uni0628": (500, ((0, 0, 500, 150),)),
        "uni0644_uni0627": (520, ((0, 0, 500, 700),)),
        "uni0628_uni0627": (610, ((0, 0, 600, 700),)),
    }
    data = draw_ttf(glyphs, features="feature liga { sub uni0644 uni0627 by uni0644_uni0627; sub uni0628 uni0627 by uni0628_uni0627; } liga;")
    font = settled(Build.of(stepped(NASKH, data, Step.CHARACTERS))).font
    assert [[font.shaped(text, features={"liga": optional}).width for text in ("لا", "با")] for optional in (True, False)] == [[520.0, 610.0], [520.0, 800.0]]


def test_a_persian_face_sets_the_persian_form_of_an_arabic_letter(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """A face covering Persian alone shapes an Arabic kaf as the Persian one in Persian text and as itself elsewhere, its joining forms reached in every language system the build adds."""
    face = copy.replace(NASKH, coverage=copy.replace(NASKH.coverage, languages=(PERSIAN,)))
    data = draw_ttf({
        "uni0627": (300, ((100, 0, 200, 700),)),
        **dict.fromkeys(("uni0643", "uni0643.init"), (500, ((0, 0, 500, 600),))),
        **dict.fromkeys(("uni06A9", "uni06A9.init"), (520, ((0, 0, 500, 500),))),
    })
    font = settled(Build.of(stepped(face, data, Step.CHARACTERS))).font
    assert [font.shaped("\u0643", language=language).names for language in ("fa", "ar", None)] == [("uni06A9",), ("uni0643",), ("uni0643",)]


def test_a_language_keeps_its_letters_and_the_forms_the_original_draws_for_it(stepped: Callable[[Face, bytes, Step], Source]) -> None:
    """An Urdu tteh is left out of a Persian face and kept once a language needs it, its presentation form with it, and the Urdu four an original sets by `locl` still shapes in Urdu alone."""
    urdu = Language(system="URD ", required=frozenset({0x0679}), zero=0x06F0)
    face = copy.replace(NASKH, coverage=copy.replace(NASKH.coverage, languages=(PERSIAN, urdu)))
    assert None not in {NASKH.coverage.exclusion(0x0679), NASKH.coverage.exclusion(0xFB66)}
    rect = ((50, 0, 350, 400),)
    data = draw_ttf(
        {"uni0627": (300, ((100, 0, 200, 700),)), "uni0679": (500, rect), "uni06F4": (400, rect), "uni06F4.urdu": (420, rect)},
        features="languagesystem DFLT dflt;\nlanguagesystem arab dflt;\nlanguagesystem arab URD;\nfeature locl { script arab; language URD; sub uni06F4 by uni06F4.urdu; } locl;",
    )
    font = settled(Build.of(stepped(face, data, Step.CHARACTERS))).font
    assert {0x0679, 0xFB66} <= font.encoded.keys()
    assert [font.shaped("\u06f4", language=language).width for language in ("ur", "fa")] == [420.0, 400.0]
