"""Face declarations, coverage exclusions, glyph naming/roles, GSUB/GPOS importing, ornament import, and offline checksum verification."""

from io import BytesIO
from pathlib import Path

from expression import NOTHING
from fontTools.ttLib import TTFont
import httpx2
from hypothesis import given, strategies
import pytest

from rasm.records.faults import Reason
from rasm.testing.fonts import draw_ttf
from rasm.testing.outcomes import refused, settled
from rasm.typography.faces.coverage import Coverage
from rasm.typography.faces.declaration import Face, OrnamentFace, TextNaskh
from rasm.typography.faces.glyphs import Control, Digit, Glyph, Letter, Ligature, Mark, Ornament, Sign, Space
from rasm.typography.faces.importing import imported
from rasm.typography.faces.joining import fetched, Joining
from rasm.typography.faces.layout import Contextual, Ligatures, Single

# --- [VALUES] ---------------------------------------------------------------------------

NASKH = Face(family="Probe", style="Regular", genre=TextNaskh())

_SUB_REC = '<SubstLookupRecord index="0"><SequenceIndex value="0"/><LookupListIndex value="0"/></SubstLookupRecord>'
_CONTEXTUAL_LOOKUPS = (
    '<LookupType value="1"/><LookupFlag value="0"/><SingleSubst index="0"><Substitution in="a" out="d"/></SingleSubst>',
    (
        '<LookupType value="5"/><LookupFlag value="0"/><ContextSubst index="0" Format="1">'
        f'<Coverage><Glyph value="a"/></Coverage><SubRuleSet index="0"><SubRule index="0"><Input index="0" value="b"/>{_SUB_REC}</SubRule></SubRuleSet></ContextSubst>'
    ),
    (
        '<LookupType value="5"/><LookupFlag value="0"/><ContextSubst index="0" Format="2">'
        '<Coverage><Glyph value="a"/></Coverage><ClassDef><ClassDef glyph="a" class="1"/><ClassDef glyph="b" class="2"/></ClassDef>'
        f'<SubClassSet index="0" empty="1"/><SubClassSet index="1"><SubClassRule index="0"><Class index="0" value="2"/>{_SUB_REC}</SubClassRule></SubClassSet></ContextSubst>'
    ),
    f'<LookupType value="5"/><LookupFlag value="0"/><ContextSubst index="0" Format="3"><Coverage index="0"><Glyph value="a"/></Coverage><Coverage index="1"><Glyph value="b"/></Coverage>{_SUB_REC}</ContextSubst>',
    (
        '<LookupType value="6"/><LookupFlag value="0"/><ChainContextSubst index="0" Format="1">'
        '<Coverage><Glyph value="a"/></Coverage><ChainSubRuleSet index="0"><ChainSubRule index="0">'
        f'<Backtrack index="0" value="c"/><Backtrack index="1" value="b"/><LookAhead index="0" value="b"/>{_SUB_REC}</ChainSubRule></ChainSubRuleSet></ChainContextSubst>'
    ),
    (
        '<LookupType value="6"/><LookupFlag value="0"/><ChainContextSubst index="0" Format="2">'
        '<Coverage><Glyph value="a"/></Coverage><BacktrackClassDef><ClassDef glyph="c" class="1"/><ClassDef glyph="b" class="2"/></BacktrackClassDef>'
        '<InputClassDef><ClassDef glyph="a" class="1"/></InputClassDef><LookAheadClassDef><ClassDef glyph="b" class="1"/></LookAheadClassDef>'
        '<ChainSubClassSet index="0" empty="1"/><ChainSubClassSet index="1"><ChainSubClassRule index="0">'
        f'<Backtrack index="0" value="1"/><Backtrack index="1" value="2"/><LookAhead index="0" value="1"/>{_SUB_REC}</ChainSubClassRule></ChainSubClassSet></ChainContextSubst>'
    ),
    (
        '<LookupType value="6"/><LookupFlag value="0"/><ChainContextSubst index="0" Format="3">'
        '<BacktrackCoverage index="0"><Glyph value="c"/></BacktrackCoverage><BacktrackCoverage index="1"><Glyph value="b"/></BacktrackCoverage>'
        f'<InputCoverage index="0"><Glyph value="a"/></InputCoverage><LookAheadCoverage index="0"><Glyph value="b"/></LookAheadCoverage>{_SUB_REC}</ChainContextSubst>'
    ),
)

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="session")
def glyph_seed() -> Glyph:
    """Returns one imported glyph whose name type is the public value under test."""
    return settled(imported(draw_ttf({"a": (500, ())}), NASKH, frozendict())).named["a"]


# --- [TESTS] ----------------------------------------------------------------------------

# --- [COVERAGE]


@pytest.mark.parametrize(
    "code, fragment",
    [
        pytest.param(0x0679, "South Asian", id="direct-south-asian"),
        pytest.param(0xFB66, "South Asian", id="presentation-form-of-excluded"),
        pytest.param(0x0600, "Subtending", id="subtending-sign"),
        pytest.param(0x00AD, "Soft hyphen", id="soft-hyphen"),
        pytest.param(0xE123, "Private Use", id="private-use-area"),
    ],
)
def test_coverage_exclusion_detects_direct_and_decomposed_codes(code: int, fragment: str) -> None:
    """`Coverage.exclusion` matches both directly excluded code points and presentation forms whose decomposition names an excluded code point."""
    reason = Coverage().exclusion(code).map(lambda item: item.reason).to_optional()
    assert reason is not None
    assert fragment in reason


@pytest.mark.parametrize("code", [pytest.param(0x0628, id="required-arabic-beh"), pytest.param(0x0041, id="kept-basic-latin")])
def test_coverage_exclusion_keeps_required_and_kept_codes(code: int) -> None:
    """`Coverage.exclusion` returns `NOTHING` for required Arabic and kept basic Latin code points."""
    assert Coverage().exclusion(code) is NOTHING


# --- [NAMES]


@pytest.mark.parametrize(
    "face, expected",
    [(Face(family="Bannai", style="Bold Italic"), ("Bannai", "Bannai-BoldItalic")), (Face(family="Bannai", style="Regular", suffix="Outline"), ("Bannai Outline", "BannaiOutline-Regular"))],
)
def test_face_derives_typographic_and_postscript_names(face: Face, expected: tuple[str, str]) -> None:
    """Family, optional suffix, and style form the typographic and compact PostScript names."""
    assert (face.typographic, face.postscript) == expected


@given(
    codes=strategies.lists(strategies.sampled_from((0x0041, 0x002B, 0x00B1, 0x0627, 0x0628, 0x0644, 0x06F0, 0x1EE00)), min_size=1, max_size=3),
    suffixes=strategies.lists(strategies.sampled_from(("alt1", "far", "pnum", "calt2")), max_size=2),
    form_index=strategies.integers(min_value=0, max_value=3),
)
def test_glyph_name_roundtrips_parse_and_text_across_codes_forms_and_suffixes(glyph_seed: Glyph, codes: list[int], suffixes: list[str], form_index: int) -> None:
    """`GlyphName.parse(name.text) == name` across AGL, `uniXXXX`, `uXXXXX`, ligatures, all four positional forms, and variant suffixes."""
    name_type, form_type = type(glyph_seed.name), type(glyph_seed.name.form)
    form = tuple(form_type)[form_index]
    built = name_type(stem=tuple(codes), form=form, suffixes=tuple(suffixes))
    assert name_type.parse(built.text) == built
    assert name_type.parse(".notdef") == name_type(stem=".notdef")
    assert form_type.joined(right=form.right, left=form.left) is form


# --- [JOINING]


@pytest.mark.parametrize(
    "code, expected",
    [
        pytest.param(0x0628, Joining.DUAL, id="listed-dual"),
        pytest.param(0x0627, Joining.RIGHT, id="listed-right"),
        pytest.param(0x0640, Joining.CAUSING, id="listed-causing"),
        pytest.param(0x064E, Joining.TRANSPARENT, id="unlisted-mn-mark"),
        pytest.param(0x200C, Joining.TRANSPARENT, id="unlisted-cf-control"),
        pytest.param(0x20DD, Joining.TRANSPARENT, id="unlisted-me-enclosing"),
        pytest.param(0x0041, Joining.NONE, id="unlisted-latin-letter"),
    ],
)
def test_joining_of_classifies_listed_transparent_and_non_joining_codes(code: int, expected: Joining) -> None:
    """`Joining.of` reads listed UCD joining types and defaults unlisted `Mn`/`Me`/`Cf` to `TRANSPARENT` and everything else to `NONE`."""
    joinings = frozendict({0x0627: (Joining.RIGHT, "ALEF"), 0x0628: (Joining.DUAL, "BEH"), 0x0640: (Joining.CAUSING, "No_Joining_Group")})
    assert Joining.of(joinings, code) is expected


def test_fetched_refuses_checksum_mismatch_and_transport_error_offline(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """Downloading bytes with a mismatched SHA-256 fails with `Reason.OUTSIDE` without writing to cache, and a transport error fails with `Reason.FAILED`."""
    bad_response = httpx2.Response(200, content=b"corrupt arabic shaping data", request=httpx2.Request("GET", "https://example.invalid"))
    monkeypatch.setattr("httpx2.get", lambda *_args, **_kwargs: bad_response)
    refused(fetched(tmp_path), Reason.OUTSIDE)
    assert not any(tmp_path.rglob("*"))

    monkeypatch.setattr("httpx2.get", lambda *_args, **_kwargs: (_ for _ in ()).throw(httpx2.ConnectError("offline")))
    refused(fetched(tmp_path), Reason.FAILED)


# --- [IMPORTING]


def test_imported_assigns_canonical_names_and_roles_across_scripts_and_forms() -> None:
    """`imported` formats AGL `<0x0600`, `uniXXXX`, `uXXXXX`, ligature stems, and positional form suffixes while classifying all seven text roles and mark sides."""
    rect = ((10, 0, 90, 100),)
    glyphs = {
        "g_space": (250, ()),
        "g_zwnj": (0, ()),
        **dict.fromkeys(("g_lat", "g_beh", "g_beh_init", "g_lam_alef_fina", "g_digit", "g_astral"), (500, rect)),
        **dict.fromkeys(("g_alef", "g_lam", "g_lam_init", "g_alef_fina"), (300, rect)),
        **dict.fromkeys(("g_fatha", "g_kasra"), (0, rect)),
    }
    cmap = {0x0020: "g_space", 0x200C: "g_zwnj", 0x0041: "g_lat", 0x0627: "g_alef", 0x0628: "g_beh", 0x0644: "g_lam", 0x064E: "g_fatha", 0x0650: "g_kasra", 0x06F3: "g_digit", 0x1EE00: "g_astral"}
    features = (
        "feature init { sub g_beh by g_beh_init; sub g_lam by g_lam_init; } init;\n"
        "feature fina { sub g_alef by g_alef_fina; } fina;\n"
        "feature rlig { sub g_lam_init g_alef_fina by g_lam_alef_fina; } rlig;"
    )
    joinings = frozendict({0x0627: (Joining.RIGHT, "ALEF"), 0x0628: (Joining.DUAL, "BEH"), 0x0644: (Joining.DUAL, "LAM")})
    source = settled(imported(draw_ttf(glyphs, cmap=cmap, features=features), NASKH, joinings))

    assert {".notdef", "space", "uni200C", "A", "uni0627", "uni0628", "uni0628.init", "uni0644_uni0627", "uni064E", "uni0650", "uni06F3", "u1EE00"} <= source.named.keys()
    assert tuple(type(source.named[name].role) for name in ("space", "uni200C", "A", "uni0628")) == (Space, Control, Sign, Letter)
    assert source.named["uni0628.init"].name.form.left
    assert not source.named["uni0628.init"].name.form.right
    assert isinstance(source.named["uni0644_uni0627"].role, Ligature)
    assert source.named["uni0644_uni0627"].role.components == ("uni0644.init", "uni0627.fina")
    assert any(isinstance(lookup, Ligatures) and (("uni0644.init", "uni0627.fina"), "uni0644_uni0627") in lookup.rules for lookup in source.lookups)
    assert isinstance(source.named["uni06F3"].role, Digit)
    assert source.named["uni06F3"].role.zero == 0x06F0
    assert isinstance(source.named["uni064E"].role, Mark)
    assert str(source.named["uni064E"].role.side) == "top"
    assert isinstance(source.named["uni0650"].role, Mark)
    assert str(source.named["uni0650"].role.side) == "bottom"


@pytest.mark.parametrize("payload", [b"", b"not a font", b"\x00\x01\x00\x00" + b"\x00" * 16])
def test_imported_refuses_corrupt_bytes_as_unreadable(payload: bytes) -> None:
    """Truncated, table-less, or non-font bytes are refused with `Reason.UNREADABLE`."""
    refused(imported(payload, NASKH, frozendict()), Reason.UNREADABLE, subject=NASKH.postscript)


def test_imported_decodes_all_six_contextual_and_chaining_gsub_formats() -> None:
    """`imported` decodes `ContextSubst` and `ChainContextSubst` formats 1, 2, and 3 into `Contextual` rules with backtrack reversed and nested lookups attached."""
    feature_refs = "".join(f'<LookupListIndex index="{idx}" value="{idx + 1}"/>' for idx, _ in enumerate(_CONTEXTUAL_LOOKUPS[1:]))
    lookups = "".join(f'<Lookup index="{idx}">{body}</Lookup>' for idx, body in enumerate(_CONTEXTUAL_LOOKUPS))
    gsub_xml = (
        f'<ttFont><GSUB><Version value="0x00010000"/>'
        f'<ScriptList><ScriptRecord index="0"><ScriptTag value="DFLT"/><Script><DefaultLangSys><ReqFeatureIndex value="65535"/><FeatureIndex index="0" value="0"/></DefaultLangSys></Script></ScriptRecord></ScriptList>'
        f'<FeatureList><FeatureRecord index="0"><FeatureTag value="calt"/><Feature>{feature_refs}</Feature></FeatureRecord></FeatureList>'
        f"<LookupList>{lookups}</LookupList></GSUB></ttFont>"
    ).encode()
    data = draw_ttf(dict.fromkeys("abcd", (300, ((0, 0, 100, 100),))), cmap={0x0627: "a", 0x0628: "b", 0x062A: "c"})
    with TTFont(BytesIO(data)) as font, BytesIO(gsub_xml) as layout, BytesIO() as compiled:
        font.importXML(layout)
        font.save(compiled)
        source = settled(imported(compiled.getvalue(), NASKH, frozendict()))

    contextuals = tuple(lookup.rules for lookup in source.lookups if isinstance(lookup, Contextual))
    assert tuple(map(len, contextuals)) == (1,) * 6
    chains = tuple(*rules for rules in contextuals)
    alef, beh, teh = ("uni0627",), ("uni0628",), ("uni062A",)
    assert tuple((rule.backtrack, tuple(names for names, _ in rule.input), rule.lookahead) for rule in chains) == (*(((), (alef, beh), ()),) * 3, *(((beh, teh), (alef,), (beh,)),) * 3)
    assert tuple(tuple(len(applied) for _, applied in rule.input) for rule in chains) == ((1, 0),) * 3 + ((1,),) * 3
    assert all(isinstance(nested, Single) and tuple(nested.mapping.items()) == (("uni0627", "uni0627.alt0"),) for rule in chains for nested in rule.input[0][1])


@pytest.mark.parametrize(
    "features, expected_kind",
    [pytest.param("feature calt { sub a by b c; } calt;", "MultipleSubst", id="multiple-subst"), pytest.param("feature salt { sub a from [b c]; } salt;", "AlternateSubst", id="alternate-subst")],
)
def test_imported_refuses_unsupported_gsub_lookup_kinds(features: str, expected_kind: str) -> None:
    """`MultipleSubst` and `AlternateSubst` lookups are refused with `Reason.OUTSIDE` naming the unsupported subtable."""
    rect = ((0, 0, 100, 100),)
    data = draw_ttf({"a": (300, rect), "b": (300, rect), "c": (300, rect)}, cmap={0x0627: "a", 0x0628: "b", 0x062A: "c"}, features=features)
    faults = refused(imported(data, NASKH, frozendict()), Reason.OUTSIDE, subject=f"{NASKH.postscript} GSUB")
    assert expected_kind in faults[0].message


def test_imported_prioritizes_primary_script_digits_canonical_and_disambiguates_gid() -> None:
    """BFS naming favors primary script over Latin, lead digits over Arabic-Indic, canonical codes over presentation forms, and appends `.gid{N}` on name collisions."""
    rect = ((0, 0, 100, 100),)
    glyphs = dict.fromkeys(("shared_script", "shared_digit", "beh_init_a", "beh_init_b"), (300, rect))
    cmap = {0x0041: "shared_script", 0x0628: "shared_script", 0x0660: "shared_digit", 0x06F0: "shared_digit", 0xFE91: "beh_init_a"}
    features = "feature init { sub shared_script by beh_init_b; } init;"
    source = settled(imported(draw_ttf(glyphs, cmap=cmap, features=features), NASKH, frozendict()))
    assert source.encoded[0x0628] == "uni0628"
    assert source.encoded[0x0041] == "uni0628"
    assert source.encoded[0x06F0] == "uni06F0"
    assert source.encoded[0x0660] == "uni06F0"
    assert "uni0628.init" in source.named
    assert any(name.startswith("uni0628.init.gid") for name in source.named)


def test_imported_extracts_gpos_mark_base_ligature_and_mark_mark_majority_anchors() -> None:
    """GPOS Type 4, Type 5, and Type 6 attachment anchors assign each mark class to its majority `Side` and emit `_1`/`_2` suffixes on ligatures."""
    rect = ((0, 0, 100, 100),)
    glyphs = {"uni0628": (500, rect), **dict.fromkeys(("uni0644", "uni0627"), (300, rect)), "uni0644_uni0627": (600, rect), **dict.fromkeys(("uni064E", "uni064F", "uni0650", "uni0651"), (0, rect))}
    features = (
        "markClass [uni064E uni064F] <anchor 10 20> @ABOVE;\n"
        "markClass uni0650 <anchor -5 -15> @BELOW;\n"
        "markClass uni0651 <anchor 0 5> @SHADDA;\n"
        "feature rlig { sub uni0644 uni0627 by uni0644_uni0627; } rlig;\n"
        "feature mark {\n"
        "  pos base uni0628 <anchor 250 400> mark @ABOVE <anchor 250 -100> mark @BELOW;\n"
        "  pos ligature uni0644_uni0627 <anchor 450 500> mark @ABOVE ligComponent <anchor 150 520> mark @ABOVE;\n"
        "} mark;\n"
        "feature mkmk { pos mark uni064E <anchor 10 120> mark @SHADDA; } mkmk;\n"
        "table GDEF { GlyphClassDef [uni0628 uni0644 uni0627], [uni0644_uni0627], [uni064E uni064F uni0650 uni0651], ; } GDEF;"
    )
    cmap = {0x0628: "uni0628", 0x0644: "uni0644", 0x0627: "uni0627", 0x064E: "uni064E", 0x064F: "uni064F", 0x0650: "uni0650", 0x0651: "uni0651"}
    source = settled(imported(draw_ttf(glyphs, cmap=cmap, features=features), NASKH, frozendict()))

    expected = {
        ("uni0628", "top"): (250, 400),
        ("uni0628", "bottom"): (250, -100),
        ("uni0644_uni0627", "top_1"): (450, 500),
        ("uni0644_uni0627", "top_2"): (150, 520),
        ("uni064E", "_top"): (10, 20),
        ("uni064E", "top"): (10, 120),
        ("uni0650", "_bottom"): (-5, -15),
    }
    assert {(name, anchor): source.named[name].anchor(anchor).map(lambda item: (item.x, item.y)).to_optional() for name, anchor in expected} == expected


def test_imported_ornament_face_preserves_drawn_names_maps_spaces_and_drops_blank_ornaments() -> None:
    """`OrnamentFace` import retains original names on drawn ornaments, maps `Zs` spaces by code point, and omits blank ornaments."""
    data = draw_ttf({"space": (250, ()), "rosette": (400, ((0, 0, 400, 400),)), "blank_slot": (400, ())}, cmap={0x0020: "space", 0xE000: "rosette", 0xE001: "blank_slot"})
    source = settled(imported(data, OrnamentFace(family="Flora", style="Regular"), frozendict()))
    assert "rosette" in source.named
    assert isinstance(source.named["rosette"].role, Ornament)
    assert isinstance(source.named["space"].role, Space)
    assert "blank_slot" not in source.named
    assert source.glyph("blank_slot") is NOTHING
