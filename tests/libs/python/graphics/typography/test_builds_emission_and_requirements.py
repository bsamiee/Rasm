"""Shaping binaries, corpora, expectations, end-to-end font construction/WOFF2, feature emission chunking, remaining requirements, and `verified`."""

import functools
from io import BytesIO
from pathlib import Path

from expression import NOTHING, Ok, Some
from fontTools.ttLib import TTFont
import msgspec
import pytest

from rasm_records import Reason
from rasm_testing import refused, settled
from rasm_typography import (
    Binary,
    compressed,
    constructed,
    Corpus,
    Coverage,
    Covered,
    Distinct,
    DotMatrix,
    Expectations,
    Expected,
    Face,
    Finding,
    Identity,
    Joining,
    JoinParity,
    LigatureArea,
    LineMetrics,
    MarkLine,
    metered,
    OrnamentFace,
    Reachable,
    requirements,
    Ringed,
    Seam,
    Sheared,
    TextNaskh,
    verified,
    VerticalMetrics,
)

# --- [CONSTANTS] ------------------------------------------------------------------------

NASKH = Face(family="Probe", style="Regular", genre=TextNaskh())

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [BINARY_CORPUS_AND_EXPECTED]


def test_binary_of_refuses_invalid_bytes_and_ttfont_matches_bytes_shaping(font: functools.partial[bytes]) -> None:
    """`Binary.of` refuses unreadable bytes, `Binary(TTFont)` topo-sorts tables matching byte-backed shaping, empty text produces empty `Shaped`, and equality follows byte value vs table identity."""
    refused(Binary.of(b"not a font"), Reason.UNREADABLE)

    data = font({"a": (400, ((0, 0, 350, 500),)), "b": (450, ((0, 0, 400, 500),))}, {0x0061: "a", 0x0062: "b"})
    from_bytes = settled(Binary.of(data))
    from_table = Binary(data=TTFont(BytesIO(data)))

    assert from_bytes == Binary(data=data)
    assert from_table != Binary(data=TTFont(BytesIO(data)))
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
    assert len(filled.pairs()) == 4
    assert filled.word_runs == ("\u0627", "\u0627 \u064e \u0628", "\u0628")


def test_expected_roundtrips_deterministic_json_refuses_bad_json_and_detects_regressions(font: functools.partial[bytes], corpus: Corpus) -> None:
    """`Expected` serializes deterministically with trailing newline, refuses malformed JSON as `Reason.INVALID`, and detects both changed shaping and forbidden `.notdef` glyphs."""
    refused(Expected.decoded(b"{bad"), Reason.INVALID)

    base = font({"a": (400, ((0, 0, 350, 500),)), "b": (450, ((0, 0, 400, 500),))}, {0x0061: "a", 0x0062: "b"})
    altered = font({"a": (500, ((0, 0, 350, 500),)), "b": (450, ((0, 0, 400, 500),))}, {0x0061: "a", 0x0062: "b"})
    missing = font({"a": (400, ((0, 0, 350, 500),))}, {0x0061: "a"})

    active = msgspec.structs.replace(corpus, prose=frozendict({"fa": ("ab",)}))
    approved = Expected.of(Binary(data=base), active)
    raw = approved.encoded
    assert raw.endswith(b"\n")
    assert raw == approved.encoded
    assert settled(Expected.decoded(raw)) == approved
    assert not approved.regressed(Binary(data=base))
    assert any(subject == "ab" for subject, _, _ in approved.regressed(Binary(data=altered)))
    assert any(bound == "no forbidden glyph" for _, _, bound in approved.regressed(Binary(data=missing)))


# --- [CONSTRUCTED_EMISSION_AND_WOFF2]


def test_constructed_ornament_and_text_faces_compile_deterministically_emit_stat_and_roundtrip_woff2(
    font: functools.partial[bytes], corpus: Corpus, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """`constructed` executes planned rules, writes UFO + `STAT` + `metered` tables, produces byte-identical `compiled()` bytes, compresses valid WOFF2, and prefixes rule refusals."""
    joinings = frozendict({0x0627: (Joining.RIGHT, "ALEF"), 0x0628: (Joining.DUAL, "BEH"), 0x0640: (Joining.CAUSING, "No_Joining_Group")})
    monkeypatch.setattr("rasm_typography._builds.fetched", lambda _cache: Ok(joinings))

    ornament_data = font({"space": (300, ()), "rosette": (400, ((40, 0, 360, 400),))}, {0x0020: "space", 0xE000: "rosette"})
    ornament_face = OrnamentFace(family="Flora", style="Regular")
    ornament_built = settled(constructed(Binary(data=ornament_data), ornament_face, corpus, cache=tmp_path))
    ttf_one, ttf_two = settled(ornament_built.compiled()), settled(ornament_built.compiled())
    assert ttf_one == ttf_two
    assert "STAT" in ornament_built.font
    woff2 = compressed(ttf_one)
    assert woff2.startswith(b"wOF2")
    decoded = TTFont(BytesIO(woff2))
    assert decoded.getGlyphOrder() == ornament_built.font.getGlyphOrder()
    assert decoded.getBestCmap() == ornament_built.font.getBestCmap()

    updated = VerticalMetrics(ascender=920, descender=-280, win_ascent=950, win_descent=310)
    metered(ornament_built.font, ornament_built.ufo.info, updated)
    header = Binary(data=ornament_built.font).header
    assert (header.hhea.ascent, header.hhea.descent) == (920, -280)
    assert (header.os2.us_win_ascent, header.os2.us_win_descent) == (950, 310)
    assert (ornament_built.ufo.info.ascender, ornament_built.ufo.info.descender) == (920, -280)

    text_glyphs = {
        "space": (300, ()),
        "uni0627": (300, ((100, 0, 200, 700),)),
        "uni0628": (500, ((50, 0, 450, 150), (215, -200, 285, -130))),
        "uni0628.init": (500, ((0, 0, 450, 150), (215, -200, 285, -130))),
        "uni0628.medi": (500, ((0, 0, 500, 150), (215, -200, 285, -130))),
        "uni0628.fina": (500, ((50, 0, 500, 150), (215, -200, 285, -130))),
        "uni0640": (300, ((0, 0, 300, 150),)),
        "uni064E": (0, ((-60, 0, 60, 50),)),
    }
    text_features = "feature init { sub uni0628 by uni0628.init; } init;\nfeature medi { sub uni0628 by uni0628.medi; } medi;\nfeature fina { sub uni0628 by uni0628.fina; } fina;"
    text_data = font(text_glyphs, {0x0020: "space", 0x0627: "uni0627", 0x0628: "uni0628", 0x0640: "uni0640", 0x064E: "uni064E"}, text_features)
    text_built = settled(constructed(Binary(data=text_data), NASKH, msgspec.structs.replace(corpus, prose=frozendict({"fa": ("ببا",)})), cache=tmp_path))
    assert settled(text_built.compiled()) == settled(text_built.compiled())
    assert "GDEF" in text_built.font
    assert "GPOS" in text_built.font
    assert "feature mark" in text_built.ufo.features.text

    no_medi = font({"uni0627": text_glyphs["uni0627"], "uni0628": text_glyphs["uni0628"]}, {0x0627: "uni0627", 0x0628: "uni0628"})
    faults = refused(constructed(Binary(data=no_medi), NASKH, corpus, cache=tmp_path), Reason.ABSENT)
    assert str(faults[0].member).startswith("joins ")


def test_feature_writer_chunks_contextual_rules_at_64_isolates_ligatures_and_orders_mark_lifts(font: functools.partial[bytes], corpus: Corpus, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """`FeatureWriter` inserts `subtable;` every 64 contextual rules, isolates ligature rules into subtables, shares repeated classes, emits `ignore sub`, and places generated `mark` before custom `Lifts`."""
    joinings = frozendict({0x0627: (Joining.RIGHT, "ALEF"), 0x0628: (Joining.DUAL, "BEH"), 0x0644: (Joining.DUAL, "LAM"), 0x064A: (Joining.DUAL, "YEH")})
    monkeypatch.setattr("rasm_typography._builds.fetched", lambda _cache: Ok(joinings))

    extras = {f"g{i:02d}": (300, ((0, 0, 100, 100),)) for i in range(66)}
    glyphs = {
        "uni0627": (300, ((100, 0, 200, 700),)),
        "uni0628": (600, ((0, 0, 600, 150), (265, -200, 335, -130))),
        "uni0628.init": (600, ((0, 0, 600, 150), (265, -200, 335, -130))),
        "uni0628.medi": (600, ((0, 0, 600, 150), (265, -200, 335, -130))),
        "uni0644": (300, ((100, 0, 200, 700),)),
        "uni064A": (500, ((0, 0, 500, 150),)),
        "uni064A.fina": (500, ((0, 0, 500, 150), (500, -300, 1000, -200))),
        "uni0650": (0, ((-60, -40, 60, 0),)),
        "uni0644_uni0627": (500, ((0, 0, 500, 700),)),
        "uni0628_uni0627": (600, ((0, 0, 600, 700),)),
        **extras,
    }
    cmap = {
        0x0627: "uni0627",
        0x0628: "uni0628",
        0x0644: "uni0644",
        0x064A: "uni064A",
        0x0650: "uni0650",
        **{0x0041 + i: f"g{i:02d}" for i in range(26)},
        **{0x0061 + i: f"g{26 + i:02d}" for i in range(26)},
        **{0x00C0 + i: f"g{52 + i:02d}" for i in range(14)},
    }
    ctx_lines = (*(f"  sub [uni0628 uni0644] g00' g{i:02d} by g{i:02d};" for i in range(1, 66)), "  ignore sub [uni0628 uni0644] g00' g00;")
    features = (
        "feature init { sub uni0628 by uni0628.init; } init;\n"
        "feature medi { sub uni0628 by uni0628.medi; } medi;\n"
        "feature fina { sub uni064A by uni064A.fina; } fina;\n"
        "feature liga { sub uni0644 uni0627 by uni0644_uni0627; sub uni0628 uni0627 by uni0628_uni0627; } liga;\n"
        "feature calt {\n" + "\n".join(ctx_lines) + "\n} calt;"
    )
    data = font(glyphs, cmap, features)
    built = settled(constructed(Binary(data=data), NASKH, corpus, cache=tmp_path))
    fea = built.ufo.features.text

    assert "subtable;" in fea
    assert "ignore sub " in fea
    assert "@lookup" in fea
    mark_block = fea[fea.index("feature mark {") :]
    assert mark_block.index("lookup mark2base") < mark_block.index("lookup lookup")


# --- [REQUIREMENTS_AND_VERIFIED]


def test_expectations_requirement_reports_absent_and_regressed_shaping(font: functools.partial[bytes], corpus: Corpus) -> None:
    """`Expectations` fails with `("shaping", "absent", "approved")` when unapproved, passes when matched, and surfaces shaping regressions."""
    data = font({"a": (400, ((0, 0, 350, 500),))}, {0x0061: "a"})
    binary = Binary(data=data)
    active = msgspec.structs.replace(corpus, prose=frozendict({"fa": ("a",)}))
    approved = Expected.of(binary, active)
    assert Expectations.measured(binary, approved=NOTHING) == (("shaping", "absent", "approved"),)
    assert not Expectations.measured(binary, approved=Some(approved))
    changed = Binary(data=font({"a": (550, ((0, 0, 350, 500),))}, {0x0061: "a"}))
    assert Expectations.measured(changed, approved=Some(approved))


def test_reachable_requirement_counts_notdef_and_reports_unavailable_shaper(font: functools.partial[bytes], corpus: Corpus) -> None:
    """`Reachable` passes when all corpus text maps to drawn glyphs, counts `.notdef` hits for unmapped characters, and reports unavailable shapers."""
    binary = Binary(data=font({"a": (400, ((0, 0, 350, 500),))}, {0x0061: "a"}))
    assert not Reachable(shapers=("ot",)).measured(binary, corpus=msgspec.structs.replace(corpus, prose=frozendict({"fa": ("a",)})))
    missing = Reachable(shapers=("ot",)).measured(binary, corpus=msgspec.structs.replace(corpus, prose=frozendict({"fa": ("ab",)})))
    assert all(measured == 1.0 and bound == 0.0 for _, measured, bound in missing)
    bad_shaper = Reachable(shapers=("nonexistent-shaper",)).measured(binary, corpus=msgspec.structs.replace(corpus, prose=frozendict({"fa": ("a",)})))
    assert all(bound == "available shaper" for _, _, bound in bad_shaper)


def test_covered_requirement_flags_unmapped_required_and_unrecorded_mapped(font: functools.partial[bytes]) -> None:
    """`Covered` flags missing required codes and mapped codes outside kept blocks/exclusions while allowing kept blocks and excluded codes."""
    binary = Binary(data=font({"uni0628": (500, ((0, 0, 400, 100),)), "A": (500, ((0, 0, 400, 500),)), "cjk": (500, ((0, 0, 400, 500),))}, {0x0628: "uni0628", 0x0041: "A", 0x4E00: "cjk"}))
    cov = Coverage(required=frozenset({0x0627, 0x0628}))
    assert Covered.measured(binary, coverage=cov) == (("U+0627", "unmapped", "required"), ("U+4E00", "mapped", "required, excluded, or kept"))


def test_mark_line_and_identity_resolve_medial_and_final_zwj_forms(font: functools.partial[bytes], corpus: Corpus) -> None:
    """`MarkLine` and `Identity` resolve medial and final forms shaped under HarfBuzz ZWJ cluster merging instead of reporting `.notdef` or skipping them."""
    glyphs = {
        "uni0628": (600, ((0, 0, 600, 150), (265, -200, 335, -130))),
        "uni0628.init": (600, ((0, 0, 600, 150), (265, -200, 335, -130))),
        "uni0628.medi": (600, ((0, 0, 600, 150), (265, -200, 335, -130))),
        "uni0628.fina": (600, ((0, 0, 600, 150), (265, -200, 335, -130))),
        "uni064E": (0, ((-40, 0, 40, 50),)),
        "uni064F": (0, ((-40, 0, 40, 50),)),
        "uni200D": (0, ()),
    }
    forms_fea = "feature init { sub uni0628 by uni0628.init; } init;\nfeature medi { sub uni0628 by uni0628.medi; } medi;\nfeature fina { sub uni0628 by uni0628.fina; } fina;\n"
    aligned_fea = (
        forms_fea
        + "markClass uni064E <anchor 0 0> @A;\nmarkClass uni064F <anchor 0 0> @B;\n"
        + "feature mark { pos base [uni0628 uni0628.init uni0628.medi uni0628.fina] <anchor 300 250> mark @A <anchor 300 260> mark @B; } mark;\n"
        + "table GDEF { GlyphClassDef [uni0628 uni0628.init uni0628.medi uni0628.fina], , [uni064E uni064F], ; } GDEF;"
    )
    shifted_fea = aligned_fea.replace("260", "350")
    cmap = {0x0628: "uni0628", 0x064E: "uni064E", 0x064F: "uni064F", 0x200D: "uni200D"}
    active = msgspec.structs.replace(corpus, letters=(0x0628,), vowel_stacks=("\u064e", "\u064f"))
    assert not MarkLine().measured(Binary(data=font(glyphs, cmap, aligned_fea)), corpus=active)
    breaches = MarkLine().measured(Binary(data=font(glyphs, cmap, shifted_fea)), corpus=active)
    assert tuple(subject for subject, _, _ in breaches) == ("uni0628", "uni0628.init", "uni0628.medi", "uni0628.fina")

    lost_medi_dot = glyphs | {"uni0628.medi": (600, ((0, 0, 600, 150),))}
    id_breaches = Identity().measured(Binary(data=font(lost_medi_dot, cmap, forms_fea)), original=Binary(data=font(glyphs, cmap, forms_fea)), corpus=active)
    assert tuple(subject for subject, _, _ in id_breaches) == ("uni0628.medi",)


@pytest.mark.parametrize(
    "liga_rect, expected_aspects",
    [
        pytest.param((0, 0, 500, 600), (), id="healthy-ligature"),
        pytest.param((0, 0, 500, 50), ("uni0644_uni0627 area",), id="collapsed-area"),
        pytest.param((0, 0, 100, 600), ("uni0644_uni0627 area", "uni0644_uni0627 span"), id="collapsed-area-and-span"),
    ],
)
def test_ligature_area_requirement_detects_collapsed_area_and_span(font: functools.partial[bytes], liga_rect: tuple[int, int, int, int], expected_aspects: tuple[str, ...]) -> None:
    """`LigatureArea` checks both filled area against summed component areas and horizontal span against advance."""
    glyphs = {"uni0644": (300, ((0, 0, 200, 600),)), "uni0627": (300, ((0, 0, 200, 600),)), "uni0644_uni0627": (600, (liga_rect,))}
    data = font(glyphs, {0x0644: "uni0644", 0x0627: "uni0627"}, "feature rlig { sub uni0644 uni0627 by uni0644_uni0627; } rlig;")
    assert tuple(subject for subject, _, _ in LigatureArea().measured(Binary(data=data))) == expected_aspects


def test_join_parity_requirement_detects_kerned_joined_pairs(font: functools.partial[bytes], corpus: Corpus) -> None:
    """`JoinParity` passes when joined pairs ignore `kern` and reports non-zero `(on - off) / upm` shifts when a joined pair is kerned."""
    glyphs = {"uni0628": (500, ((0, 0, 500, 150),)), "uni0628.init": (500, ((0, 0, 500, 150),)), "uni0627": (300, ((100, 0, 200, 700),)), "uni0627.fina": (300, ((100, 0, 300, 700),))}
    base_fea = "feature init { sub uni0628 by uni0628.init; } init;\nfeature fina { sub uni0627 by uni0627.fina; } fina;"
    kerned_fea = base_fea + "\nfeature kern { pos uni0628.init <-60 0 -60 0> uni0627.fina <0 0 0 0>; } kern;"
    cmap = {0x0628: "uni0628", 0x0627: "uni0627"}
    joinings = frozendict({0x0628: (Joining.DUAL, "BEH"), 0x0627: (Joining.RIGHT, "ALEF")})
    active = msgspec.structs.replace(corpus, words=("با",))
    assert not JoinParity.measured(Binary(data=font(glyphs, cmap, base_fea)), corpus=active, joinings=joinings)
    breaches = JoinParity.measured(Binary(data=font(glyphs, cmap, kerned_fea)), corpus=active, joinings=joinings)
    assert len(breaches) == 1
    assert abs(breaches[0][1]) == pytest.approx(0.06)


def test_distinct_requirement_flags_same_script_duplicates_and_allows_cross_script_sharing(font: functools.partial[bytes]) -> None:
    """`Distinct` flags identical drawings within one decimal script while allowing Persian and Arabic-Indic scripts to share drawings."""
    shared_cross = font(
        {"uni06F0": (400, ((50, 0, 350, 400),)), "uni06F1": (400, ((150, 0, 250, 600),)), "uni0660": (400, ((50, 0, 350, 400),))}, {0x06F0: "uni06F0", 0x06F1: "uni06F1", 0x0660: "uni0660"}
    )
    assert not Distinct().measured(Binary(data=shared_cross))

    dup_same = font({"uni06F0": (400, ((50, 0, 350, 400),)), "uni06F1": (400, ((50, 0, 350, 400),))}, {0x06F0: "uni06F0", 0x06F1: "uni06F1"})
    ((subject, measured, bound),) = Distinct().measured(Binary(data=dup_same))
    assert (subject, bound) == ("uni06F0 uni06F1", 0.9)
    assert measured == pytest.approx(1.0)


def test_line_metrics_requirement_flags_pitch_outside_band_and_win_clipping(font: functools.partial[bytes], corpus: Corpus) -> None:
    """`LineMetrics` passes when pitch sits inside band and win covers every glyph, and flags out-of-band pitch and win ascent/descent clipping."""
    tall = Binary(data=font({"a": (500, ((0, -400, 400, 950),))}, {0x0061: "a"}))
    ok = Binary(data=font({"a": (500, ((0, -200, 400, 700),))}, {0x0061: "a"}))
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


def test_requirements_ornament_and_verified_end_to_end(font: functools.partial[bytes], corpus: Corpus, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """`requirements` selects `(Covered, LineMetrics)` for ornament faces and `verified` accumulates typed `Finding`s end-to-end."""
    face = OrnamentFace(family="Flora", style="Regular")
    assert tuple(type(req) for req in requirements(face)) == (Covered, LineMetrics)

    monkeypatch.setattr("rasm_typography._requirements.fetched", lambda _cache: Ok(frozendict()))
    good = Binary(data=font({"uniE000": (500, ((0, -200, 400, 700),))}, {0xE000: "uniE000"}))
    cov = Coverage(required=frozenset({0xE000}))
    assert not settled(verified(good, face, coverage=cov, original=good, corpus=corpus, approved=NOTHING, cache=tmp_path))

    bad = Binary(data=font({"uniE000": (500, ((0, -400, 400, 950),))}, {0xE000: "uniE000"}))
    findings = settled(verified(bad, face, coverage=Coverage(required=frozenset({0xE000, 0xE001})), original=good, corpus=corpus, approved=NOTHING, cache=tmp_path))
    assert all(isinstance(item, Finding) for item in findings)
    assert {(item.requirement, item.subject) for item in findings} >= {("coverage", "U+E001"), ("metrics", "win ascent at uniE000"), ("metrics", "win descent at uniE000")}
