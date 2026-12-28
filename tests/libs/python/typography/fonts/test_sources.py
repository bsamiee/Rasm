"""Glyph names and joining data, and fonts imported as sources: names, substitutions, attachments, and the fonts built of them again."""

from io import BytesIO

from fontTools.ttLib import TTFont
from hypothesis import given, strategies

from rasm.fonts.builds import Build
from rasm.fonts.corpora import Corpus
from rasm.fonts.faces import Face
from rasm.fonts.opentype import OpenTypeFont
from rasm.fonts.scripts.joining import joining_group, JoiningType
from rasm.fonts.scripts.languages import Coverage
from rasm.fonts.sources.glyphs import Source
from rasm.fonts.sources.importing import imported
from rasm.fonts.sources.lookups import ChainedSubstitution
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


def _source(data: bytes, /) -> Source:
    return settled(imported(OpenTypeFont(data=data), NASKH))


# --- [TESTS] ----------------------------------------------------------------------------

# --- [NAMES]


@given(
    codes=strategies.lists(strategies.sampled_from((0x0041, 0x002B, 0x00B1, 0x0627, 0x0628, 0x0644, 0x06F0, 0x1EE00)), min_size=1, max_size=3),
    suffixes=strategies.lists(strategies.sampled_from(("alt1", "far", "pnum", "calt2")), max_size=2),
    form=strategies.sampled_from(Form),
)
def test_glyph_names_read_back_from_their_text(codes: list[int], suffixes: list[str], form: Form) -> None:
    """A name reads back from the text it writes, through Adobe names, `uniXXXX`, `uXXXXX`, ligatures, positional forms and variant suffixes."""
    name = GlyphName(stem=tuple(codes), form=form, suffixes=tuple(suffixes))
    assert GlyphName.parse(name.text) == name


def test_glyphs_are_named_by_the_characters_and_substitutions_that_reach_them() -> None:
    """Glyphs of any name take the Adobe name of their character, digits two languages share the first one's, and the rest their form, their ligature, or their glyph number where a name is taken."""
    encoded = {"space": "space", "joiner": "uni200C", "latin": "A", "astral": "u1EE00", "digit": "uni06F0", "alef": "uni0627", "beh": "uni0628", "lam": "uni0644"}
    names = encoded | {"initial": "uni0628.init", "other": "uni0628.init.gid10", "final": "uni0627.fina", "lam_initial": "uni0644.init", "ligature": "uni0644_uni0627"}
    cmap = {0x0020: "space", 0x200C: "joiner", 0x0041: "latin", 0x1EE00: "astral", 0x0660: "digit", 0x06F0: "digit", 0x0627: "alef", 0x0628: "beh", 0x0644: "lam", 0xFE91: "initial"}
    features = "feature init { sub beh by other; sub lam by lam_initial; } init;\nfeature fina { sub alef by final; } fina;\nfeature rlig { sub lam_initial final by ligature; } rlig;"
    source = _source(draw_ttf(dict.fromkeys(names, (500, ((10, 0, 90, 100),))), cmap=cmap, features=features))
    assert dict(zip(names, (glyph.name.text for glyph in source.glyphs[1:]), strict=True)) == names


def test_joining_follows_unicode_and_its_rule_for_characters_its_table_leaves_out() -> None:
    """A listed control keeps its own type and a letter its group, while a mark the table leaves out is transparent and a letter it leaves out joins nothing."""
    types = {0x0628: JoiningType.DUAL, 0x200C: JoiningType.NONE, 0x064E: JoiningType.TRANSPARENT, 0x0041: JoiningType.NONE}
    assert {code: JoiningType.of(code) for code in types} == types
    assert (joining_group(0x06CC), joining_group(0x0621)) == ("FARSI YEH", None)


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


def test_imported_refuses_a_lookup_a_source_holds_no_record_for() -> None:
    """A reverse chaining substitution is refused with `Reason.OUTSIDE` naming its lookup, kind and feature."""
    data = draw_ttf(dict.fromkeys("abc", (300, ((0, 0, 100, 100),))), features="feature calt { rsub a' c by b; } calt;")
    faults = refused(imported(OpenTypeFont(data=data), NASKH), Reason.OUTSIDE, subject=f"{NASKH.postscript} GSUB")
    assert "lookup 0 ReverseChainSingleSubst of calt" in faults[0].message


def test_imported_reads_mark_attachment_as_anchors_of_the_side_each_class_marks() -> None:
    """Attachments of marks to bases, ligatures and marks become `top` and `bottom` anchors, a ligature's numbered by its letters from the first."""
    rect = ((0, 0, 100, 100),)
    marks = ("uni064E", "uni0650", "uni0651")
    glyphs = {**dict.fromkeys(("uni0628", "uni0644", "uni0627", "uni0644_uni0627"), (500, rect)), **dict.fromkeys(marks, (0, rect))}
    features = (
        "markClass uni064E <anchor 10 20> @ABOVE;\nmarkClass uni0650 <anchor -5 -15> @BELOW;\nmarkClass uni0651 <anchor 0 5> @SHADDA;\n"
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
        ("uni0650", "_bottom"): (-5, -15),
        ("uni0651", "_top"): (0, 5),
    }
