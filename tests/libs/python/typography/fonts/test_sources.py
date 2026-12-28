"""Names of faces and glyphs, joining data, and fonts imported as sources: names, roles, substitutions, attachments, and the fonts built of them again."""

from io import BytesIO

from fontTools.ttLib import TTFont
from hypothesis import given, strategies
import pytest

from rasm.fonts.builds import Build
from rasm.fonts.corpora import Corpus
from rasm.fonts.faces import Face, OrnamentFace
from rasm.fonts.opentype import OpenTypeFont
from rasm.fonts.scripts.joining import JoiningType
from rasm.fonts.scripts.languages import Coverage
from rasm.fonts.sources.glyphs import Role, Source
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
def test_glyph_name_roundtrips_parse_and_text_across_codes_forms_and_suffixes(codes: list[int], suffixes: list[str], form: Form) -> None:
    """A name reads back from the text it writes, through Adobe names, `uniXXXX`, `uXXXXX`, ligatures, all four positional forms, and variant suffixes, and a form from the sides it joins on."""
    name = GlyphName(stem=tuple(codes), form=form, suffixes=tuple(suffixes))
    assert GlyphName.parse(name.text) == name
    assert GlyphName.parse(".notdef") == GlyphName(stem=".notdef")
    assert Form.joined(right=form.right, left=form.left) is form


# --- [JOINING]


@pytest.mark.parametrize(
    "code, expected",
    [
        pytest.param(0x0628, JoiningType.DUAL, id="listed-dual"),
        pytest.param(0x0627, JoiningType.RIGHT, id="listed-right"),
        pytest.param(0x0640, JoiningType.CAUSING, id="listed-causing"),
        pytest.param(0x200C, JoiningType.NONE, id="listed-non-joining-control"),
        pytest.param(0x064E, JoiningType.TRANSPARENT, id="unlisted-mn-mark"),
        pytest.param(0x20DD, JoiningType.TRANSPARENT, id="unlisted-me-enclosing"),
        pytest.param(0x0041, JoiningType.NONE, id="unlisted-latin-letter"),
    ],
)
def test_joining_of_classifies_listed_transparent_and_non_joining_codes(code: int, expected: JoiningType) -> None:
    """A character has the joining type `ArabicShaping.txt` lists, and one it leaves out is transparent as a mark or format control and joins nothing otherwise."""
    assert JoiningType.of(code) is expected


# --- [IMPORTING]


def test_imported_assigns_canonical_names_and_roles_across_scripts_and_forms() -> None:
    """A glyph is named by its character in Adobe's, `uniXXXX` or `uXXXXX` form, an Arabic one before a Latin one and a digit of the first language before another's, else by its form, its ligature, or its glyph number where a name is taken, and has the role of its character."""
    expected = {
        "space": ("space", Role.SPACE),
        "joiner": ("uni200C", Role.CONTROL),
        "latin": ("A", Role.SIGN),
        "astral": ("u1EE00", Role.SIGN),
        "digit": ("uni06F0", Role.DIGIT),
        "alef": ("uni0627", Role.LETTER),
        "beh": ("uni0628", Role.LETTER),
        "lam": ("uni0644", Role.LETTER),
        "initial": ("uni0628.init", Role.LETTER),
        "other": ("uni0628.init.gid10", Role.LETTER),
        "final": ("uni0627.fina", Role.LETTER),
        "lam_initial": ("uni0644.init", Role.LETTER),
        "ligature": ("uni0644_uni0627", Role.LIGATURE),
        "fatha": ("uni064E", Role.MARK),
        "kasra": ("uni0650", Role.MARK),
    }
    cmap = {
        0x0020: "space",
        0x200C: "joiner",
        0x0041: "latin",
        0x1EE00: "astral",
        0x0627: "alef",
        0x0644: "lam",
        0x064E: "fatha",
        0x0650: "kasra",
        0xFE91: "initial",
        **dict.fromkeys((0x0660, 0x06F0), "digit"),
        **dict.fromkeys((0x0042, 0x0628), "beh"),
    }
    features = "feature init { sub beh by other; sub lam by lam_initial; } init;\nfeature fina { sub alef by final; } fina;\nfeature rlig { sub lam_initial final by ligature; } rlig;"
    source = _source(draw_ttf(dict.fromkeys(expected, (500, ((10, 0, 90, 100),))), cmap=cmap, features=features))
    assert dict(zip(expected, ((glyph.name.text, glyph.role) for glyph in source.glyphs[1:]), strict=True)) == expected
    assert [source.encoded[code] for code in (0x0660, 0x06F0, 0x0042, 0x0628)] == ["uni06F0", "uni06F0", "uni0628", "uni0628"]
    assert source.named["uni0628.init"].name.form is Form.INIT
    (joined,) = (lookup.rules for lookup in source.lookups if isinstance(lookup, Substitution) and "rlig" in lookup.features)
    assert joined == {("uni0644.init", "uni0627.fina"): ("uni0644_uni0627",)}


@pytest.mark.parametrize("payload", [b"", b"not a font", b"\x00\x01\x00\x00" + b"\x00" * 16])
def test_imported_refuses_corrupt_bytes_as_unreadable(payload: bytes) -> None:
    """Truncated, table-less, or non-font bytes are refused with `Reason.UNREADABLE`."""
    refused(OpenTypeFont.of(payload).bind(lambda font: imported(font, NASKH)), Reason.UNREADABLE)


def test_imported_ornament_face_preserves_drawn_names_maps_spaces_and_drops_blank_ornaments() -> None:
    """An ornament set retains the original names of drawn ornaments, maps spaces by code point, and omits blank ornaments."""
    data = draw_ttf({"space": (250, ()), "rosette": (400, ((0, 0, 400, 400),)), "blank_slot": (400, ())}, cmap={0x0020: "space", 0xE000: "rosette", 0xE001: "blank_slot"})
    source = _source(data, OrnamentFace(family="Flora", style="Regular"))
    assert (source.named["rosette"].role, source.named["space"].role) == (Role.ORNAMENT, Role.SPACE)
    assert "blank_slot" not in source.named


# --- [LOOKUPS]


def test_imported_decodes_all_six_contextual_and_chaining_gsub_formats() -> None:
    """`ContextSubst` and `ChainContextSubst` of formats 1, 2 and 3 read as one rule each, the backtrack, stored nearest first, in text order, with the nested substitution at its position."""
    references = "".join(f'<LookupListIndex index="{index}" value="{index + 1}"/>' for index in range(len(_CONTEXTUAL_LOOKUPS) - 1))
    lookups = "".join(f'<Lookup index="{index}">{body}</Lookup>' for index, body in enumerate(_CONTEXTUAL_LOOKUPS))
    system = '<DefaultLangSys><ReqFeatureIndex value="65535"/><FeatureIndex index="0" value="0"/></DefaultLangSys>'
    gsub = (
        '<ttFont><GSUB><Version value="0x00010000"/>'
        f'<ScriptList><ScriptRecord index="0"><ScriptTag value="DFLT"/><Script>{system}</Script></ScriptRecord></ScriptList>'
        f'<FeatureList><FeatureRecord index="0"><FeatureTag value="calt"/><Feature>{references}</Feature></FeatureRecord></FeatureList>'
        f"<LookupList>{lookups}</LookupList></GSUB></ttFont>"
    )
    with TTFont(BytesIO(draw_ttf(dict.fromkeys("abcd", (300, ((0, 0, 100, 100),)))))) as font, BytesIO(gsub.encode()) as layout, BytesIO() as compiled:
        font.importXML(layout)
        font.save(compiled)
        source = _source(compiled.getvalue())

    decoded = tuple(
        (rule.backtrack, tuple((names, tuple(nested.rules for nested in applied)) for names, applied in rule.input), rule.lookahead)
        for lookup in source.lookups
        if isinstance(lookup, ChainedSubstitution)
        for rule in lookup.rules
    )
    replaced = (("a",), (frozendict({("a",): ("d",)}),))
    assert decoded == (((), (replaced, (("b",), ())), ()),) * 3 + (((("b",), ("c",)), (replaced,), (("b",),)),) * 3


def test_a_font_built_of_an_original_shapes_as_it_does() -> None:
    """A letter `ccmp` parts, alternates `salt` offers, and a ligature listed before a longer one, which one subtable would order by length, shape alike, `aalt` left out as feature code refuses the systems a source registers it under."""
    rect = ((50, 0, 250, 400),)
    glyphs = dict.fromkeys(("uni0622", "uni0627", "uni0628", "uni0628.wide", "uni0628.tall", "a", "b", "c", "a_b", "a_b_c"), (300, rect)) | {"uni0653": (0, rect)}
    features = (
        "feature aalt { feature salt; } aalt;\nfeature ccmp { sub uni0622 by uni0627 uni0653; } ccmp;\nfeature salt { sub uni0628 from [uni0628.wide uni0628.tall]; } salt;\n"
        "feature liga { sub a b by a_b; subtable; sub a b c by a_b_c; } liga;"
    )
    font = settled(Build.of(_source(draw_ttf(glyphs, features=features)))).font
    assert font.shaped("\u0622").names == ("uni0653", "uni0627")
    assert len({font.shaped("\u0628", features={"salt": pick}).names for pick in range(3)}) == 3
    assert font.shaped("abc").names == ("a_b", "c")


def test_imported_refuses_unsupported_gsub_lookup_kinds() -> None:
    """A reverse chaining substitution is refused with `Reason.OUTSIDE` naming its lookup, kind and feature."""
    data = draw_ttf(dict.fromkeys("abc", (300, ((0, 0, 100, 100),))), features="feature calt { rsub a' c by b; } calt;")
    faults = refused(imported(OpenTypeFont(data=data), NASKH), Reason.OUTSIDE, subject=f"{NASKH.postscript} GSUB")
    assert "lookup 0 ReverseChainSingleSubst of calt" in faults[0].message


def test_imported_extracts_gpos_mark_base_ligature_and_mark_mark_majority_anchors() -> None:
    """Attachments of marks to bases, ligatures and marks become anchors on the side each mark class takes, `top` or `bottom`, a ligature's numbered by its letters from the first."""
    rect = ((0, 0, 100, 100),)
    marks = ("uni064E", "uni064F", "uni0650", "uni0651")
    glyphs = {**dict.fromkeys(("uni0628", "uni0644", "uni0627", "uni0644_uni0627"), (500, rect)), **dict.fromkeys(marks, (0, rect))}
    features = (
        "markClass [uni064E uni064F] <anchor 10 20> @ABOVE;\nmarkClass uni0650 <anchor -5 -15> @BELOW;\nmarkClass uni0651 <anchor 0 5> @SHADDA;\n"
        "feature rlig { sub uni0644 uni0627 by uni0644_uni0627; } rlig;\n"
        "feature mark {\n"
        "  pos base uni0628 <anchor 250 400> mark @ABOVE <anchor 250 -100> mark @BELOW;\n"
        "  pos ligature uni0644_uni0627 <anchor 450 500> mark @ABOVE ligComponent <anchor 150 520> mark @ABOVE;\n"
        "} mark;\n"
        "feature mkmk { pos mark uni064E <anchor 10 120> mark @SHADDA; } mkmk;\n"
        f"table GDEF {{ GlyphClassDef [uni0628 uni0644 uni0627], [uni0644_uni0627], [{' '.join(marks)}], ; }} GDEF;"
    )
    source = _source(draw_ttf(glyphs, features=features))
    assert {(name, anchor.name): (anchor.x, anchor.y) for name in glyphs for anchor in source.named[name].anchors} == {
        ("uni0628", "top"): (250, 400),
        ("uni0628", "bottom"): (250, -100),
        ("uni0644_uni0627", "top_1"): (450, 500),
        ("uni0644_uni0627", "top_2"): (150, 520),
        ("uni064E", "_top"): (10, 20),
        ("uni064E", "top"): (10, 120),
        ("uni064F", "_top"): (10, 20),
        ("uni0650", "_bottom"): (-5, -15),
        ("uni0651", "_top"): (0, 5),
    }
