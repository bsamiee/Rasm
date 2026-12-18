"""Shaping binaries, corpora, expectations, end-to-end font construction/WOFF2, feature emission chunking, remaining requirements, and `verified`."""

from functools import partial
from io import BytesIO

from expression import NOTHING, Some
from fontTools.pens.boundsPen import BoundsPen
from fontTools.ttLib import TTFont
import msgspec
import pytest

from rasm.records import Reason
from rasm.testing import refused, settled
from rasm.testing.bench import fixture_cache_filter
from rasm.testing.fonts import draw_ttf, probe_font
from rasm.typography.builds import compressed, constructed, metered
from rasm.typography.faces.coverage import Coverage
from rasm.typography.faces.declaration import DotMatrix, Face, OrnamentFace, Ringed, Sheared, TextNaskh
from rasm.typography.faces.glyphs import Joining, VerticalMetrics
from rasm.typography.requirements import (
    Covered,
    Distinct,
    Expectations,
    Identity,
    JoinParity,
    LigatureArea,
    LineMetrics,
    MarkClearance,
    MarkLine,
    MarkSide,
    PartClearance,
    Reachable,
    requirements,
    Seam,
    verified,
)
from rasm.typography.shaping.corpus import Corpus
from rasm.typography.shaping.expectations import Expected
from rasm.typography.shaping.runs import Binary

# --- [TYPES] ----------------------------------------------------------------------------

type _Rect = tuple[int, int, int, int]

# --- [CONSTANTS] ------------------------------------------------------------------------

NASKH = Face(family="Probe", style="Regular", genre=TextNaskh())
BEH = {"uni0628": (600, ((0, 0, 600, 150), (265, -200, 335, -130)))}
_BOUNDED = (
    pytest.param(50, id="peak", marks=pytest.mark.limit_memory("16 MB")),
    pytest.param(50, id="leaks", marks=pytest.mark.limit_leaks("0 B", filter_fn=fixture_cache_filter())),
    pytest.param(50, id="objects", marks=pytest.mark.limit_leaked_objects()),
)

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [BINARY_CORPUS_AND_EXPECTED]


def test_binary_of_refuses_invalid_bytes_and_ttfont_matches_bytes_shaping() -> None:
    """`Binary.of` refuses unreadable bytes, `Binary(TTFont)` topo-sorts tables matching byte-backed shaping, empty text produces empty `Shaped`, and equality follows byte value vs table identity."""
    refused(Binary.of(b"not a font"), Reason.UNREADABLE)

    data = draw_ttf({"a": (400, ((0, 0, 350, 500),)), "b": (450, ((0, 0, 400, 500),))})
    from_bytes = settled(Binary.of(data))
    from_table = Binary(data=TTFont(BytesIO(data)))

    assert (from_bytes.upem, from_bytes.order, from_bytes.encoded) == (from_table.upem, from_table.order, from_table.encoded)
    assert from_bytes.shaped("ab") == from_table.shaped("ab")
    assert from_bytes.shaped("ab").width == 850.0
    assert len(from_bytes.shaped("ab").clusters) == 2
    assert not from_bytes.shaped("").placed
    assert not from_bytes.shaped("").serialized


def test_corpus_derives_languages_lines_zwj_forms_pairs_and_isolated_mark_word_runs(corpus: Corpus) -> None:
    """`Corpus` appends `None` default language, deduplicates `lines`, wraps `forms` in 4 ZWJ contexts, builds ordered `pairs`, and keeps mark-only words between their neighbors."""
    filled = msgspec.structs.replace(corpus, prose=frozendict({"fa": ("اب", "اب"), "ar": ("با",)}), words=("\u0627 \u064e ب",), letters=(0x0628, 0x062A))
    assert filled.languages == ("fa", "ar", None)
    assert filled.plain == ("اب", "اب", "با")
    assert filled.lines == ("اب", "با", "\u0627 \u064e ب")
    assert Corpus.forms(0x0628, "\u064e") == ("ب\u064e", "ب\u064e\u200d", "\u200dب\u064e\u200d", "\u200dب\u064e")
    assert filled.pairs() == ("بب", "بت", "تب", "تت")
    assert filled.word_runs == ("\u0627", "\u0627 \u064e \u0628", "\u0628")


def test_expected_roundtrips_deterministic_json_refuses_bad_json_and_detects_regressions(corpus: Corpus) -> None:
    """`Expected` serializes deterministically with trailing newline, refuses malformed JSON as `Reason.INVALID`, and detects both changed shaping and forbidden `.notdef` glyphs."""
    refused(Expected.decoded(b"{bad"), Reason.INVALID)

    glyphs = {"a": (400, ((0, 0, 350, 500),)), "b": (450, ((0, 0, 400, 500),))}
    base = Binary(data=draw_ttf(glyphs))
    altered = Binary(data=draw_ttf(glyphs | {"a": (500, glyphs["a"][1])}))
    missing = Binary(data=draw_ttf({"a": glyphs["a"]}))

    active = msgspec.structs.replace(corpus, prose=frozendict({"fa": ("ab",)}))
    approved = Expected.of(base, active)
    raw = approved.encoded
    assert raw.endswith(b"\n")
    assert settled(Expected.decoded(raw)) == approved
    assert Expectations.measured(base, approved=NOTHING) == (("shaping", "absent", "approved"),)
    assert not Expectations.measured(base, approved=Some(approved))
    assert {subject for subject, _, _ in Expectations.measured(altered, approved=Some(approved))} == {"ab"}
    assert any(bound == "no forbidden glyph" for _, _, bound in Expectations.measured(missing, approved=Some(approved)))


# --- [CONSTRUCTED_EMISSION_AND_WOFF2]


def test_constructed_ornament_and_text_faces_compile_deterministically_emit_stat_and_roundtrip_woff2(corpus: Corpus) -> None:
    """`constructed` executes planned rules, writes UFO + `STAT` + `metered` tables, produces byte-identical `compiled()` bytes, compresses valid WOFF2, and prefixes rule refusals."""
    joinings = frozendict({0x0627: (Joining.RIGHT, "ALEF"), 0x0628: (Joining.DUAL, "BEH"), 0x0640: (Joining.CAUSING, "No_Joining_Group")})

    ornament_data = draw_ttf({"space": (300, ()), "rosette": (400, ((40, 0, 360, 400),))}, cmap={0x0020: "space", 0xE000: "rosette"})
    ornament_face = OrnamentFace(family="Flora", style="Regular")
    ornament_built = settled(constructed(Binary(data=ornament_data), ornament_face, corpus, joinings=joinings))
    ttf_one = settled(ornament_built.compiled())
    assert "STAT" in ornament_built.font
    woff2 = compressed(ttf_one)
    assert woff2.startswith(b"wOF2")
    decoded = TTFont(BytesIO(woff2))
    assert decoded.getGlyphOrder() == ornament_built.font.getGlyphOrder()
    cmap = decoded.getBestCmap()
    assert cmap is not None
    assert set(cmap) == {0x0020, 0x00A0, 0xE000}
    assert cmap[0x0020] == cmap[0x00A0]
    glyphs = decoded.getGlyphSet()
    bounds = BoundsPen(glyphs)
    glyphs[cmap[0xE000]].draw(bounds)
    assert bounds.bounds == (40, 0, 360, 400)

    updated = VerticalMetrics(ascender=920, descender=-280, win_ascent=950, win_descent=310)
    metered(ornament_built.font, ornament_built.ufo.info, updated)
    header = Binary(data=ornament_built.font).header
    assert (header.hhea.ascent, header.hhea.descent) == (920, -280)
    assert (header.os2.us_win_ascent, header.os2.us_win_descent) == (950, 310)
    assert (ornament_built.ufo.info.ascender, ornament_built.ufo.info.descender) == (920, -280)

    text_data, _, _ = probe_font(2, with_features=True, required=(0x0627, 0x0628))
    text_corpus = msgspec.structs.replace(corpus, prose=frozendict({"fa": ("ببا",)}))
    text_built, repeated = (settled(constructed(Binary(data=text_data), NASKH, text_corpus, joinings=joinings)) for _ in range(2))
    assert settled(text_built.compiled()) == settled(repeated.compiled())
    assert "GDEF" in text_built.font
    assert "GPOS" in text_built.font
    assert "feature mark" in text_built.ufo.features.text

    no_medi = draw_ttf(BEH | {"uni0627": (300, ((100, 0, 200, 700),))})
    faults = refused(constructed(Binary(data=no_medi), NASKH, corpus, joinings=joinings), Reason.ABSENT)
    assert str(faults[0].member).startswith("joins ")


def test_feature_writer_chunks_contextual_rules_at_64_isolates_ligatures_and_orders_mark_lifts(corpus: Corpus) -> None:
    """`FeatureWriter` inserts `subtable;` every 64 contextual rules, isolates ligature rules into subtables, shares repeated classes, emits `ignore sub`, and places generated `mark` before custom `Lifts`."""
    joinings = frozendict({0x0627: (Joining.RIGHT, "ALEF"), 0x0628: (Joining.DUAL, "BEH"), 0x0644: (Joining.DUAL, "LAM"), 0x064A: (Joining.DUAL, "YEH")})

    names = tuple(f"uni{code:04X}" for code in (*range(0x41, 0x5B), *range(0x61, 0x7B), *range(0xC0, 0xCE)))
    root, *contexts = names
    glyphs = {
        **dict.fromkeys(("uni0627", "uni0644"), (300, ((100, 0, 200, 700),))),
        **dict.fromkeys(("uni0628", "uni0628.init", "uni0628.medi"), BEH["uni0628"]),
        "uni064A": (500, ((0, 0, 500, 150),)),
        "uni064A.fina": (500, ((0, 0, 500, 150), (500, -300, 1000, -200))),
        "uni0650": (0, ((-60, -40, 60, 0),)),
        "uni0644_uni0627": (500, ((0, 0, 500, 700),)),
        "uni0628_uni0627": (600, ((0, 0, 600, 700),)),
        **dict.fromkeys(names, (300, ((0, 0, 100, 100),))),
    }
    ctx = (*(f"sub [uni0628 uni0644] {root}' {name} by {name};" for name in contexts), f"ignore sub [uni0628 uni0644] {root}' {root};")
    features = f"feature liga {{ sub uni0644 uni0627 by uni0644_uni0627; sub uni0628 uni0627 by uni0628_uni0627; }} liga;\nfeature calt {{ {' '.join(ctx)} }} calt;"
    data = draw_ttf(glyphs, features=features)
    built = settled(constructed(Binary(data=data), NASKH, corpus, joinings=joinings))
    fea = built.ufo.features.text

    assert "subtable;" in fea
    assert "ignore sub " in fea
    assert "@lookup" in fea
    mark_block = fea[fea.index("feature mark {") :]
    assert mark_block.index("lookup mark2base") < mark_block.index("lookup lookup")


# --- [REQUIREMENTS_AND_VERIFIED]


def test_reachable_requirement_counts_notdef_and_reports_unavailable_shaper(corpus: Corpus) -> None:
    """`Reachable` passes when all corpus text maps to drawn glyphs, counts `.notdef` hits for unmapped characters, and reports unavailable shapers."""
    binary = Binary(data=draw_ttf({"a": (400, ((0, 0, 350, 500),))}))
    assert not Reachable(shapers=("ot",)).measured(binary, corpus=msgspec.structs.replace(corpus, prose=frozendict({"fa": ("a",)})))
    missing = Reachable(shapers=("ot",)).measured(binary, corpus=msgspec.structs.replace(corpus, prose=frozendict({"fa": ("ab",)})))
    assert missing == (("ab under ot fa", 1.0, 0.0), ("ab under ot dflt", 1.0, 0.0))
    bad_shaper = Reachable(shapers=("nonexistent-shaper",)).measured(binary, corpus=msgspec.structs.replace(corpus, prose=frozendict({"fa": ("a",)})))
    assert tuple((subject, bound) for subject, _, bound in bad_shaper) == (("a under nonexistent-shaper fa", "available shaper"), ("a under nonexistent-shaper dflt", "available shaper"))


def test_covered_requirement_flags_unmapped_required_and_unrecorded_mapped() -> None:
    """`Covered` flags missing required codes and mapped codes outside kept blocks/exclusions while allowing kept blocks and excluded codes."""
    binary = Binary(data=draw_ttf(dict.fromkeys(("uni0628", "A", "uniE000", "uni4E00", "uni0410"), (500, ((0, 0, 400, 100),)))))
    cov = Coverage(required=frozenset({0x0627, 0x0628}))
    assert Covered.measured(binary, coverage=cov) == (("U+0627", "unmapped", "required"), ("U+0410", "mapped", "required, excluded, or kept"), ("U+4E00", "mapped", "required, excluded, or kept"))


def test_mark_line_and_identity_resolve_medial_and_final_zwj_forms(corpus: Corpus) -> None:
    """`MarkLine` and `Identity` resolve medial and final forms shaped under HarfBuzz ZWJ cluster merging instead of reporting `.notdef` or skipping them."""
    glyphs = {
        **dict.fromkeys(("uni0628", "uni0628.init", "uni0628.medi"), BEH["uni0628"]),
        "uni0628.fina": BEH["uni0628"],
        **dict.fromkeys(("uni064E", "uni064F"), (0, ((-40, 0, 40, 50),))),
        "uni200D": (0, ()),
    }
    aligned_fea = (
        "markClass uni064E <anchor 0 0> @A;\nmarkClass uni064F <anchor 0 0> @B;\n"
        "feature mark { pos base [uni0628 uni0628.init uni0628.medi uni0628.fina] <anchor 300 250> mark @A <anchor 300 260> mark @B; } mark;\n"
        "table GDEF { GlyphClassDef [uni0628 uni0628.init uni0628.medi uni0628.fina], , [uni064E uni064F], ; } GDEF;"
    )
    shifted_fea = aligned_fea.replace("260", "350")
    active = msgspec.structs.replace(corpus, letters=(0x0628,), vowel_stacks=("\u064e", "\u064f"))
    assert not MarkLine().measured(Binary(data=draw_ttf(glyphs, features=aligned_fea)), corpus=active)
    breaches = MarkLine().measured(Binary(data=draw_ttf(glyphs, features=shifted_fea)), corpus=active)
    assert tuple(subject for subject, _, _ in breaches) == ("uni0628", "uni0628.init", "uni0628.medi", "uni0628.fina")

    lost_medi_dot = glyphs | {"uni0628.medi": (600, ((0, 0, 600, 150),))}
    id_breaches = Identity().measured(Binary(data=draw_ttf(lost_medi_dot)), original=Binary(data=draw_ttf(glyphs)), corpus=active)
    assert tuple(subject for subject, _, _ in id_breaches) == ("uni0628.medi",)


@pytest.mark.parametrize(
    "liga_rect, expected_aspects",
    [
        pytest.param((0, 0, 500, 600), (), id="healthy-ligature"),
        pytest.param((0, 0, 500, 50), ("uni0644_uni0627 area",), id="collapsed-area"),
        pytest.param((0, 0, 100, 600), ("uni0644_uni0627 area", "uni0644_uni0627 span"), id="collapsed-area-and-span"),
    ],
)
def test_ligature_area_requirement_detects_collapsed_area_and_span(liga_rect: tuple[int, int, int, int], expected_aspects: tuple[str, ...]) -> None:
    """`LigatureArea` checks both filled area against summed component areas and horizontal span against advance."""
    glyphs = {"uni0644": (300, ((0, 0, 200, 600),)), "uni0627": (300, ((0, 0, 200, 600),)), "uni0644_uni0627": (600, (liga_rect,))}
    data = draw_ttf(glyphs, features="feature rlig { sub uni0644 uni0627 by uni0644_uni0627; } rlig;")
    assert tuple(subject for subject, _, _ in LigatureArea().measured(Binary(data=data))) == expected_aspects


def test_join_parity_requirement_detects_kerned_joined_pairs(corpus: Corpus) -> None:
    """`JoinParity` passes when joined pairs ignore `kern` and reports non-zero `(on - off) / upm` shifts when a joined pair is kerned."""
    glyphs = {"uni0628": (500, ((0, 0, 500, 150),)), "uni0628.init": (500, ((0, 0, 500, 150),)), "uni0627": (300, ((100, 0, 200, 700),)), "uni0627.fina": (300, ((100, 0, 300, 700),))}
    kerned_fea = "feature kern { pos uni0628.init <-60 0 -60 0> uni0627.fina <0 0 0 0>; } kern;"
    joinings = frozendict({0x0628: (Joining.DUAL, "BEH"), 0x0627: (Joining.RIGHT, "ALEF")})
    active = msgspec.structs.replace(corpus, words=("با",))
    assert not JoinParity.measured(Binary(data=draw_ttf(glyphs)), corpus=active, joinings=joinings)
    breaches = JoinParity.measured(Binary(data=draw_ttf(glyphs, features=kerned_fea)), corpus=active, joinings=joinings)
    assert len(breaches) == 1
    assert abs(breaches[0][1]) == pytest.approx(0.06)


@pytest.mark.parametrize(
    ("text", "visible"),
    [
        ("لا", ("uni0644_uni0627",)),
        ("بلا", ("uni0644_uni0627", "uni0628.init")),
        ("لَا", ("uni0644_uni0627",)),
        ("ل\N{ZERO WIDTH NON-JOINER}ا", ("uni0627", "uni0644")),
    ],
)
def test_probe_shapes_lam_alef_across_joining_contexts(text: str, visible: tuple[str, ...]) -> None:
    data, _, _ = probe_font(3, with_features=True, required=(0x0627, 0x0628, 0x0644))
    run = Binary(data=data).shaped(text, language="fa")
    assert tuple(glyph.glyph for glyph in run.placed if glyph.advance > 0) == visible
    assert ("uni064E" in run.names) == ("\N{ARABIC FATHA}" in text)


def test_distinct_requirement_flags_same_script_duplicates_and_allows_cross_script_sharing() -> None:
    """`Distinct` flags identical drawings within one decimal script while allowing Persian and Arabic-Indic scripts to share drawings."""
    shared_cross = draw_ttf({"uni06F0": (400, ((50, 0, 350, 400),)), "uni06F1": (400, ((150, 0, 250, 600),)), "uni0660": (400, ((50, 0, 350, 400),))})
    assert not Distinct().measured(Binary(data=shared_cross))

    dup_same = draw_ttf({"uni06F0": (400, ((50, 0, 350, 400),)), "uni06F1": (400, ((50, 0, 350, 400),))})
    ((subject, measured, bound),) = Distinct().measured(Binary(data=dup_same))
    assert (subject, bound) == ("uni06F0 uni06F1", 0.9)
    assert measured == pytest.approx(1.0)


def test_line_metrics_requirement_flags_pitch_outside_band_and_win_clipping(corpus: Corpus) -> None:
    """`LineMetrics` passes when pitch sits inside band and win covers every glyph, and flags out-of-band pitch and win ascent/descent clipping."""
    tall = Binary(data=draw_ttf({"a": (500, ((0, -400, 400, 950),))}))
    ok = Binary(data=draw_ttf({"a": (500, ((0, -200, 400, 700),))}))
    assert not LineMetrics(pitch=(1.0, 1.2)).measured(ok, original=ok, corpus=corpus)
    subjects = tuple(subject for subject, _, _ in LineMetrics(pitch=(1.5, 2.0)).measured(tall, original=tall, corpus=corpus))
    assert subjects == ("line pitch", "win ascent at a", "win descent at a")


@pytest.mark.parametrize(
    "face, present, absent",
    [
        pytest.param(NASKH, {Seam, Identity}, set(), id="plain-naskh"),
        pytest.param(Face(family="Probe", style="Regular", treatments=(Ringed(),)), set(), {Seam}, id="ringed-omits-seam"),
        pytest.param(Face(family="Probe", style="Regular", genre=DotMatrix()), set(), {Identity}, id="dotmatrix-omits-identity"),
        pytest.param(Face(family="Probe", style="Regular", treatments=(Sheared(angle=10.0),)), set(), {Identity}, id="sheared-omits-identity"),
    ],
)
def test_requirements_derivation_selects_seam_and_identity_by_face(face: Face, present: set[type], absent: set[type]) -> None:
    """`requirements(face)` includes or omits `Seam` and `Identity` according to treatments and genre."""
    kinds = {type(req) for req in requirements(face)}
    assert present <= kinds
    assert kinds.isdisjoint(absent)


def test_requirements_ornament_and_verified_end_to_end(corpus: Corpus) -> None:
    """`requirements` selects `(Covered, LineMetrics)` for ornament faces and `verified` accumulates typed `Finding`s end-to-end."""
    face = OrnamentFace(family="Flora", style="Regular")
    assert tuple(type(req) for req in requirements(face)) == (Covered, LineMetrics)

    good = Binary(data=draw_ttf({"uniE000": (500, ((0, -200, 400, 700),))}))
    cov = Coverage(required=frozenset({0xE000}))
    assert not settled(verified(good, face, coverage=cov, original=good, corpus=corpus, approved=NOTHING, joinings=frozendict()))

    bad = Binary(data=draw_ttf({"uniE000": (500, ((0, -400, 400, 950),))}))
    findings = settled(verified(bad, face, coverage=Coverage(required=frozenset({0xE000, 0xE001})), original=good, corpus=corpus, approved=NOTHING, joinings=frozendict()))
    assert {(item.requirement, item.subject) for item in findings} >= {("coverage", "U+E001"), ("metrics", "win ascent at uniE000"), ("metrics", "win descent at uniE000")}


# --- [GEOMETRIC_REQUIREMENTS]


def test_part_clearance_finds_a_tail_under_the_next_part(corpus: Corpus) -> None:
    """A returning yeh drawn under the next part, the collision across ZWNJ no published checker reports."""
    glyphs = {"uni06CC": (400, ((-300, -100, 400, 100),)), "uni062E": (400, ((0, 0, 400, 300),))}
    binary = Binary(data=draw_ttf(glyphs))
    found = PartClearance(gap=0.03, dotted=True).measured(binary, corpus=msgspec.structs.replace(corpus, zwnj=("یخ",)), joinings=frozendict())
    assert [subject for subject, _, _ in found] == ["uni062E uni06CC in یخ"]


def test_mark_side_finds_a_kasra_over_the_baseline(corpus: Corpus) -> None:
    """A kasra seated above the baseline, as Mansub's original seats it on `لا`."""
    glyphs = {"uni0628": (600, ((0, 0, 600, 150),)), "uni0650": (0, ((-50, 0, 50, 50),))}
    features = "markClass uni0650 <anchor 0 0> @BELOW;\nfeature mark { pos base uni0628 <anchor 300 100> mark @BELOW; } mark;\ntable GDEF { GlyphClassDef [uni0628], , [uni0650], ; } GDEF;"
    found = MarkSide.measured(Binary(data=draw_ttf(glyphs, features=features)), corpus=msgspec.structs.replace(corpus, ligatures=("بِ",)))
    assert [subject for subject, _, _ in found] == ["uni0650 in بِ"]


@pytest.mark.parametrize("stroke,found", [((-11, 0, 100, 150), ()), ((-11, 200, 100, 350), ("uni0627.fina uni0628.init in با",))])
def test_mark_clearance_reads_a_stencil_stroke_at_a_join_as_body(corpus: Corpus, stroke: _Rect, found: tuple[str, ...]) -> None:
    """A piece of dot size crossing the baseline at its joining edge is a stencil face's joining stroke and overlaps its neighbour by the join, one above the baseline a loose piece colliding with it."""
    glyphs = {
        "uni0628": (600, ((0, 0, 600, 150), (265, -200, 335, -130))),
        "uni0628.init": (600, ((120, 0, 600, 150), stroke, (300, -200, 370, -130))),
        "uni0627": (200, ((50, 0, 150, 700),)),
        "uni0627.fina": (200, ((50, 0, 200, 700),)),
    }
    binary = Binary(data=draw_ttf(glyphs))
    measured = MarkClearance(gap=0.03, dotted=True).measured(binary, corpus=msgspec.structs.replace(corpus, words=("با",)), joinings=frozendict())
    assert tuple(subject for subject, _, _ in measured) == found


@pytest.mark.parametrize("reach,found", [pytest.param(12, (), id="overlap-at-floor"), pytest.param(11, ("ab at 12 ppem",), id="overlap-under-floor")])
def test_a_join_overlapping_by_the_least_reach_composites_at_or_above_the_band_floor(corpus: Corpus, reach: int, found: tuple[str, ...]) -> None:
    """Two glyphs overlapping by twice the reach about the middle of a 12 ppem pixel composite at the 0.87 band floor from 12 units each, the overlap `(1 - 2 * sqrt(1 - 0.87)) / 24` em rounded up, and under it from 11."""
    glyphs = {"a": (542, ((0, 0, 542 + reach, 833),)), "b": (500, ((-reach, 0, 500, 833),))}
    findings = Seam(band=(0.87, 1.58), sizes=(12,)).measured(Binary(data=draw_ttf(glyphs)), corpus=msgspec.structs.replace(corpus, seam=("ab",)))
    assert tuple(subject for subject, _, _ in findings) == found


@pytest.mark.parametrize("tail,dots,found", [((100, 850, 160, 871), 2, ()), ((100, 850, 161, 870), 1, ("uni062A",))])
def test_identity_pairs_a_piece_across_the_fragment_floor_and_finds_a_lost_dot(corpus: Corpus, tail: _Rect, dots: int, found: tuple[str, ...]) -> None:
    """A wasla tail at a quarter nuqta in the original and just over it in the build is the same piece, as on Sorb's `ٱ`, and a teh drawn with one dot loses one."""
    stem, head, teh = (100, 0, 160, 700), (60, 760, 260, 820), ((0, 0, 600, 150), (200, 250, 270, 320), (330, 250, 400, 320))
    cmap = {0x0628: "uni0628", 0x062A: "uni062A", 0x0671: "uni0671"}
    original = Binary(data=draw_ttf(BEH | {"uni062A": (600, teh), "uni0671": (300, (stem, head, (100, 850, 161, 870)))}))
    built = Binary(data=draw_ttf(BEH | {"uni062A": (600, teh[: 1 + dots]), "uni0671": (300, (stem, head, tail))}))
    assert tuple(subject for subject, _, _ in Identity().measured(built, original=original, corpus=msgspec.structs.replace(corpus, letters=tuple(cmap)))) == found


# --- [MEMORY]


@pytest.fixture(scope="module")
def spelled() -> tuple[bytes, tuple[str, ...]]:
    """Returns a probe font and runs covering every letter and medial lam-alef shaping."""
    data, _, codes = probe_font(22, with_features=True)
    return data, ("سلام", *("".join(map(chr, codes[start : start + 5])) for start in range(len(codes))))


@pytest.mark.parametrize("repeats", _BOUNDED)
def test_shaped_through_a_warm_binary_stay_bounded_and_keep_nothing(spelled: tuple[bytes, tuple[str, ...]], repeats: int) -> None:
    """Runs shaped again and again through one warm binary peak under 16 MB, each pass equal to the first, and keep no native or Python allocation and no object past each result."""
    data, texts = spelled
    shaped = partial(Binary(data=data).shaped, language="fa")
    expected = tuple(map(shaped, texts))
    assert expected[0].names == ("uni0645", "uni0644_uni0627", "uni0633.init")
    assert all(run.names and ".notdef" not in run.names for run in expected)
    assert all(tuple(map(shaped, texts)) == expected for _ in range(repeats))
