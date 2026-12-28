"""Characters a face covers, glyph names and joining data, and fonts imported as sources: names, roles, substitutions and anchors."""

from io import BytesIO

from fontTools.ttLib import TTFont
from hypothesis import given, strategies
import pytest

from rasm.fonts.builds import Build
from rasm.fonts.corpora import Corpus
from rasm.fonts.faces import Face, OrnamentFace
from rasm.fonts.opentype import OpenTypeFont
from rasm.fonts.scripts.joining import joining_group, JoiningType
from rasm.fonts.scripts.languages import Coverage
from rasm.fonts.sources.glyphs import Role, Side, Source
from rasm.fonts.sources.importing import imported
from rasm.fonts.sources.lookups import ChainedSubstitution, Substitution
from rasm.fonts.sources.names import Form, GlyphName
from rasm.records.faults import Reason
from rasm.testing.fonts import draw_ttf
from rasm.testing.outcomes import refused, settled

# --- [VALUES] ---------------------------------------------------------------------------

NASKH = Face(family="Probe", style="Regular", coverage=Coverage(texts=Corpus(prose=frozendict(fa=()))))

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

# --- [OPERATIONS] -----------------------------------------------------------------------


def _source(data: bytes, face: Face | OrnamentFace = NASKH, /) -> Source:
    return settled(imported(OpenTypeFont(data=data), face))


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
    reason = Coverage().exclusion(code)
    assert reason is not None
    assert fragment in reason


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
    form=strategies.sampled_from(Form),
)
def test_glyph_names_read_back_from_their_text(codes: list[int], suffixes: list[str], form: Form) -> None:
    """A name reads back from the text it writes, through Adobe names, `uniXXXX`, `uXXXXX`, ligatures, positional forms and variant suffixes."""
    name = GlyphName(stem=tuple(codes), form=form, suffixes=tuple(suffixes))
    assert GlyphName.parse(name.text) == name


# --- [JOINING]


@pytest.mark.parametrize(
    "code, joining, group",
    [
        pytest.param(0x0628, JoiningType.DUAL, "BEH", id="beh"),
        pytest.param(0x06CC, JoiningType.DUAL, "FARSI YEH", id="farsi-yeh"),
        pytest.param(0x0627, JoiningType.RIGHT, "ALEF", id="alef"),
        pytest.param(0x0621, JoiningType.NONE, None, id="hamza"),
        pytest.param(0x0640, JoiningType.CAUSING, None, id="tatweel"),
        pytest.param(0x064E, JoiningType.TRANSPARENT, None, id="unlisted-mark"),
        pytest.param(0x200C, JoiningType.NONE, None, id="zwnj"),
        pytest.param(0x20DD, JoiningType.TRANSPARENT, None, id="unlisted-enclosing-mark"),
        pytest.param(0x0041, JoiningType.NONE, None, id="latin"),
    ],
)
def test_joining_follows_the_unicode_table_and_its_rule_for_unlisted_characters(code: int, joining: JoiningType, group: str | None) -> None:
    """Joining types and groups are the ones of `ArabicShaping.txt`, where a mark or format control it leaves out is transparent and any other character joins nothing."""
    assert (JoiningType.of(code), joining_group(code)) == (joining, group)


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
    source = _source(draw_ttf(glyphs, cmap=cmap, features=features))

    assert {".notdef", "space", "uni200C", "A", "uni0627", "uni0628", "uni0628.init", "uni0644_uni0627", "uni064E", "uni0650", "uni06F3", "u1EE00"} <= source.named.keys()
    names = ("space", "uni200C", "A", "uni0628", "uni0628.init", "uni0644_uni0627", "uni06F3", "uni064E", "uni0650")
    assert tuple(source.named[name].role for name in names) == (Role.SPACE, Role.CONTROL, Role.SIGN, Role.LETTER, Role.LETTER, Role.LIGATURE, Role.DIGIT, Role.MARK, Role.MARK)
    assert (source.named["uni0628.init"].name.form.right, source.named["uni0628.init"].name.form.left) == (False, True)
    assert any(isinstance(lookup, Substitution) and lookup.rules.get(("uni0644.init", "uni0627.fina")) == ("uni0644_uni0627",) for lookup in source.lookups)
    assert (Side.of(0x064E), Side.of(0x0650)) == (Side.ABOVE, Side.BELOW)


@pytest.mark.parametrize("payload", [b"", b"not a font", b"\x00\x01\x00\x00" + b"\x00" * 16])
def test_imported_refuses_corrupt_bytes_as_unreadable(payload: bytes) -> None:
    """Truncated, table-less, or non-font bytes are refused with `Reason.UNREADABLE`."""
    refused(OpenTypeFont.of(payload).bind(lambda font: imported(font, NASKH)), Reason.UNREADABLE)


def test_imported_decodes_all_six_contextual_and_chaining_gsub_formats() -> None:
    """`imported` decodes `ContextSubst` and `ChainContextSubst` formats 1, 2, and 3 into chained rules with backtrack reversed and nested lookups attached."""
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
        source = _source(compiled.getvalue())

    contextuals = tuple(lookup.rules for lookup in source.lookups if isinstance(lookup, ChainedSubstitution))
    assert tuple(map(len, contextuals)) == (1,) * 6
    chains = tuple(*rules for rules in contextuals)
    alef, beh, teh = ("uni0627",), ("uni0628",), ("uni062A",)
    assert tuple((rule.backtrack, tuple(names for names, _ in rule.input), rule.lookahead) for rule in chains) == (*(((), (alef, beh), ()),) * 3, *(((beh, teh), (alef,), (beh,)),) * 3)
    assert tuple(tuple(len(applied) for _, applied in rule.input) for rule in chains) == ((1, 0),) * 3 + ((1,),) * 3
    assert {rules for rule in chains for nested in rule.input[0][1] for rules in nested.rules.items()} == {(("uni0627",), ("uni0627.alt0",))}


def test_decomposed_and_alternate_glyphs_shape_from_an_original_with_every_alternate_listed() -> None:
    """An original whose `ccmp` parts a letter, whose `salt` offers alternates, and whose `aalt` lists them all shapes the same from the font built of it, `aalt` left out as feature code refuses the systems a source registers it under."""
    rect = ((50, 0, 250, 400),)
    glyphs = dict.fromkeys(("uni0622", "uni0627", "uni0628", "uni0628.wide", "uni0628.tall"), (300, rect)) | {"uni0653": (0, rect)}
    features = "feature aalt { feature salt; } aalt;\nfeature ccmp { sub uni0622 by uni0627 uni0653; } ccmp;\nfeature salt { sub uni0628 from [uni0628.wide uni0628.tall]; } salt;"
    source = _source(draw_ttf(glyphs, features=features))
    font = settled(Build.of(source)).font
    assert font.shaped("\u0622").names == ("uni0653", "uni0627")
    assert len({font.shaped("\u0628", features={"salt": pick}).names for pick in range(3)}) == 3
    assert not any("aalt" in lookup.features for lookup in source.lookups)


def test_imported_refuses_a_lookup_a_source_holds_no_record_for() -> None:
    """A reverse chaining substitution is refused with `Reason.OUTSIDE` naming its lookup, kind and feature."""
    rect = ((0, 0, 100, 100),)
    data = draw_ttf({"a": (300, rect), "b": (300, rect), "c": (300, rect)}, cmap={0x0627: "a", 0x0628: "b", 0x062A: "c"}, features="feature calt { rsub a' c by b; } calt;")
    faults = refused(imported(OpenTypeFont(data=data), NASKH), Reason.OUTSIDE, subject=f"{NASKH.postscript} GSUB")
    assert "lookup 0 ReverseChainSingleSubst of calt" in faults[0].message


def test_imported_prioritizes_primary_script_digits_canonical_and_disambiguates_gid() -> None:
    """BFS naming favors primary script over Latin, lead digits over Arabic-Indic, canonical codes over presentation forms, and appends `.gid{N}` on name collisions."""
    rect = ((0, 0, 100, 100),)
    glyphs = dict.fromkeys(("shared_script", "shared_digit", "beh_init_a", "beh_init_b"), (300, rect))
    cmap = {0x0041: "shared_script", 0x0628: "shared_script", 0x0660: "shared_digit", 0x06F0: "shared_digit", 0xFE91: "beh_init_a"}
    features = "feature init { sub shared_script by beh_init_b; } init;"
    source = _source(draw_ttf(glyphs, cmap=cmap, features=features))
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
    source = _source(draw_ttf(glyphs, cmap=cmap, features=features))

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
    source = _source(data, OrnamentFace(family="Flora", style="Regular"))
    assert "rosette" in source.named
    assert (source.named["rosette"].role, source.named["space"].role) == (Role.ORNAMENT, Role.SPACE)
    assert "blank_slot" not in source.named
