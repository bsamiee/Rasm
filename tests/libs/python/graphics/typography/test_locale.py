"""Signs the `Locale` rebuild derives from a face's own glyphs, and the madda it seats over an alef stem."""

from collections.abc import Callable
import functools

from rasm.typography.faces.declaration import DotMatrix, Face, TextNaskh
from rasm.typography.faces.glyphs import Control, Joining, Source
from rasm.typography.faces.layout import Ligatures, Single
from rasm.typography.outlines.paths import pieces
from rasm.typography.rules.locale import Locale

# --- [CONSTANTS] ------------------------------------------------------------------------

NASKH = Face(family="Probe", style="Regular", genre=TextNaskh())

# --- [OPERATIONS] -----------------------------------------------------------------------


def test_locale_derives_the_six_signs_persian_dimensions_need(
    arabic_probe: functools.partial[bytes], rebuilt: functools.partial[Source], outers: Callable[[Source, str], tuple[tuple[float, float], ...]]
) -> None:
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
    source = rebuilt(NASKH, arabic_probe(glyphs), Locale)
    assert {0x00B1, 0x00A7, 0x2032, 0x2033, 0x2248, 0x2260} <= source.encoded.keys()
    plus, plusminus = (source.bounds(source.encoded[code]) for code in (0x002B, 0x00B1))
    assert plus is not None
    assert plusminus is not None
    assert abs((plus[1] + plus[3]) / 2 - (plusminus[1] + plusminus[3]) / 2) <= 1
    assert len(outers(source, source.encoded[0x2033])) == 2


def test_locale_seats_a_strayed_madda_over_the_alef(arabic_probe: functools.partial[bytes], rebuilt: functools.partial[Source]) -> None:
    """A madda drawn right of the alef, over the letter after it, is centred on the stem."""
    glyphs = {"uni0627": (300, ((100, 0, 160, 700),)), "uni0622": (600, ((100, 0, 160, 700), (300, 760, 500, 800)))}
    source = rebuilt(Face(family="Probe", style="Regular", genre=DotMatrix()), arabic_probe(glyphs), Locale)
    alef, madda = source.bounds("uni0627"), source.bounds("uni0622")
    assert alef is not None
    assert madda is not None
    assert abs((madda[0] + madda[2]) / 2 - (alef[0] + alef[2]) / 2) <= (alef[2] - alef[0]) / 2


def test_locale_keeps_a_final_alef_madda_over_its_stem(arabic_probe: functools.partial[bytes], rebuilt: functools.partial[Source]) -> None:
    """A final alef's madda over its stem stays, the stem read at its top, not across the joining stroke, as Pahna's `ـآ` keeps its madda apart."""
    glyphs = {"uni0627": (300, ((100, 0, 160, 700),)), "uni0622": (300, ((100, 0, 160, 700), (60, 760, 200, 800))), "uni0622.fina": (600, ((100, 0, 160, 700), (160, 0, 600, 60), (60, 760, 200, 800)))}
    source = rebuilt(NASKH, arabic_probe(glyphs), Locale)
    assert len(pieces(source.drawn("uni0622.fina").contours)) == 2
    assert source.bounds("uni0622.fina") == (60.0, 0.0, 600.0, 800.0)


def test_locale_copies_joining_group_body_composes_nfd_and_blanks_controls(arabic_probe: functools.partial[bytes], rebuilt: functools.partial[Source]) -> None:
    """Missing positional forms inherit their joining group's dotless body, canonical decompositions build component glyphs, and format controls sit blank at zero advance."""
    glyphs = {
        "uni0627": (300, ((100, 0, 160, 700),)),
        "uni0628": (600, ((0, 0, 600, 150), (265, -200, 335, -130))),
        "uni062A": (600, ((0, 0, 600, 150), (200, 250, 270, 320), (330, 250, 400, 320))),
        "uni062A.init": (500, ((0, 0, 500, 150), (200, 250, 270, 320), (330, 250, 400, 320))),
        "uni0654": (0, ((-40, 0, 40, 80),)),
    }
    joinings = frozendict({0x0627: (Joining.RIGHT, "ALEF"), 0x0628: (Joining.DUAL, "BEH"), 0x062A: (Joining.DUAL, "BEH")})
    source = rebuilt(NASKH, arabic_probe(glyphs), Locale, joinings=joinings)
    assert "uni0628.init" in source.named
    assert len(pieces(source.drawn("uni0628.init").contours)) == 1
    assert tuple(part.name for part in source.named["uni0623"].components) == ("uni0627", "uni0654")
    assert all(isinstance(source.named[key].role, Control) and source.named[key].advance == 0.0 and not source.named[key].contours for key in ("uni200C", "uni200D"))


def test_locale_scopes_farsi_locl_and_promotes_required_lam_alef_to_rlig(arabic_probe: functools.partial[bytes], rebuilt: functools.partial[Source]) -> None:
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
    source = rebuilt(NASKH, arabic_probe(glyphs, features="feature liga { sub uni0644 uni0627 by uni0644_uni0627; sub uni0628 uni0627 by uni0628_uni0627; } liga;"), Locale)
    locl = next(lookup for lookup in source.lookups if isinstance(lookup, Single) and "locl" in lookup.features)
    assert locl.features["locl"] == frozendict({("arab", "FAR "): False})
    assert locl.mapping["uni0643"] == "uni06A9"
    ligs = tuple(lookup for lookup in source.lookups if isinstance(lookup, Ligatures))
    assert any("rlig" in lookup.features and (("uni0644", "uni0627"), "uni0644_uni0627") in lookup.rules for lookup in ligs)
    assert any("liga" in lookup.features and (("uni0628", "uni0627"), "uni0628_uni0627") in lookup.rules for lookup in ligs)
