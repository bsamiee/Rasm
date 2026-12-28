"""Fonts read and shaped, corpora and shaping approvals, and whole builds: equal bytes for equal inputs, their layout and feature code, WOFF2, UFO originals, and one line across a family."""

import copy
from io import BytesIO, StringIO
from pathlib import Path

from fontTools.feaLib import ast
from fontTools.feaLib.parser import Parser
from fontTools.pens.boundsPen import BoundsPen
from fontTools.ttLib import TTFont
import pytest

from rasm.fonts.builds import Build, built
from rasm.fonts.checks import ShapingTests
from rasm.fonts.corpora import Corpus
from rasm.fonts.faces import Face, OrnamentFace
from rasm.fonts.opentype import OpenTypeFont, VerticalMetrics
from rasm.fonts.scripts.languages import Coverage
from rasm.fonts.sources.importing import imported
from rasm.records.faults import Reason
from rasm.testing.fonts import draw_ttf, probe_font
from rasm.testing.outcomes import refused, settled

# --- [VALUES] ---------------------------------------------------------------------------

NASKH = Face(family="Probe", style="Regular", coverage=Coverage(texts=Corpus(prose=frozendict(fa=()))))
BEH = {"uni0628": (600, ((0, 0, 600, 150), (265, -200, 335, -130)))}

# --- [TESTS] ----------------------------------------------------------------------------

# --- [SHAPING]


def test_font_contents_open_from_any_wrapper_and_refuse_what_is_no_font() -> None:
    """WOFF2 contents shape as the TrueType contents they wrap, bytes holding no font are refused, and empty text is an empty run."""
    refused(OpenTypeFont.of(b"not a font"), Reason.UNREADABLE)
    font = settled(OpenTypeFont.of(draw_ttf({"a": (400, ((0, 0, 350, 500),)), "b": (450, ((0, 0, 400, 500),))})))
    run, empty = font.shaped("ab"), font.shaped("")
    unwrapped = settled(OpenTypeFont.of(font.woff2))
    assert (unwrapped.upem, unwrapped.order, unwrapped.encoded, unwrapped.shaped("ab")) == (font.upem, font.order, font.encoded, run)
    assert (run.width, len(run.clusters)) == (850.0, 2)
    assert (empty.glyphs, empty.serialized) == ((), "")


def test_corpora_derive_their_runs_and_join_without_repeating_a_text() -> None:
    """A corpus shapes under each language and the default one, keeps each line once, opens a letter's four forms by joiners, pairs letters in order, and keeps a word of marks between its neighbors. Two corpora join by language."""
    filled = Corpus(prose=frozendict({"fa": ("اب", "اب"), "ar": ("با",)}), words=("\u0627 \u064e ب",), letters=(0x0628, 0x062A))
    assert filled.languages == ("fa", "ar", None)
    assert filled.plain == ("اب", "اب", "با")
    assert filled.lines == ("اب", "با", "\u0627 \u064e ب")
    assert Corpus.forms(0x0628, "\u064e") == ("ب\u064e", "ب\u064e\u200d", "\u200dب\u064e\u200d", "\u200dب\u064e")
    assert filled.pairs() == ("بب", "بت", "تب", "تت")
    assert filled.word_runs == ("\u0627", "\u0627 \u064e \u0628", "\u0628")
    joint = filled | Corpus(prose=frozendict(ar=("با", "تا")), marked=("بَ",))
    assert (joint.prose["ar"], joint.marked, joint.words) == (("با", "تا"), ("بَ",), filled.words)


def test_approved_shaping_names_the_word_that_changed_and_a_forbidden_glyph() -> None:
    """Approved tests read back from their JSON, pass on the font they were recorded from, and find the one word whose advance changed, with the glyphs of both, and the missing glyph a font without a letter shapes to."""
    refused(ShapingTests.decoded(b"{bad"), Reason.INVALID)
    glyphs = {"space": (200, ()), "a": (400, ((0, 0, 350, 500),)), "b": (450, ((0, 0, 400, 500),))}
    base, altered, missing = (OpenTypeFont(data=draw_ttf(held)) for held in (glyphs, glyphs | {"b": (500, glyphs["b"][1])}, {name: glyphs[name] for name in ("space", "a")}))

    approved = ShapingTests.of(base, Corpus(prose=frozendict(fa=("aa ab",))))
    assert approved.encoded.endswith(b"\n")
    assert settled(ShapingTests.decoded(approved.encoded)) == approved
    assert not approved.regressions(base)
    assert {(found.subject, found.measured, found.bound, found.text) for found in approved.regressions(altered)} == {
        (f"ab under {language}", "a=3+400|b=4+500", "a=3+400|b=4+450", "aa ab") for language in ("fa", "dflt")
    }
    assert (".notdef", "forbidden") in {(found.subject, found.bound) for found in approved.regressions(missing)}


# --- [CONSTRUCTION]


def test_an_ornament_set_builds_to_a_font_its_woff2_reads_back() -> None:
    """A set of one rosette and a space maps the space, the no-break space beside it and the rosette, draws the rosette where the original does, and states its axis values."""
    data = draw_ttf({"space": (300, ()), "rosette": (400, ((40, 0, 360, 400),))}, cmap={0x0020: "space", 0xE000: "rosette"})
    font = settled(built(OpenTypeFont(data=data), OrnamentFace(family="Flora", style="Regular"))).font
    with TTFont(BytesIO(font.woff2)) as read:
        cmap, glyphs = read.getBestCmap(), read.getGlyphSet()
        assert cmap is not None
        assert set(cmap) == {0x0020, 0x00A0, 0xE000}
        assert cmap[0x0020] == cmap[0x00A0]
        bounds = BoundsPen(glyphs)
        glyphs[cmap[0xE000]].draw(bounds)
        assert bounds.bounds == (40, 0, 360, 400)
        assert "STAT" in read


def test_equal_inputs_build_equal_text_fonts_with_their_marks_attached() -> None:
    """Two builds of one face are the same bytes, and the font holds glyph classes and mark positions the UFO states as feature code."""
    data, _ = probe_font(2, required=(0x0627, 0x0628))
    face = copy.replace(NASKH, coverage=Coverage(texts=Corpus(prose=frozendict(fa=("ببا",)))))
    one, two = (settled(built(OpenTypeFont(data=data), face)) for _ in range(2))
    assert one.font.data == two.font.data
    assert {"GDEF", "GPOS"} <= set(one.font.tables.keys())
    assert "feature mark" in one.ufo.features.text


def test_a_ufo_reads_as_the_font_compiled_from_it_and_equal_drawings_as_equal_bytes(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """The UFO a build writes reads as an original of its own, with the characters and drawings of the font built beside it, and one that states no date as the same bytes at any time."""
    data = draw_ttf({"a": (400, ((0, 0, 350, 500),)), "b": (450, ((0, 0, 400, 500),))})
    build = settled(imported(OpenTypeFont(data=data), NASKH).bind(Build.of))
    build.ufo.info.openTypeHeadCreated = None
    build.ufo.save(tmp_path / "Probe.ufo")

    def read(epoch: str, /) -> OpenTypeFont:
        monkeypatch.setenv("SOURCE_DATE_EPOCH", epoch)
        return settled(OpenTypeFont.read(tmp_path / "Probe.ufo"))

    font = read("0")
    assert (font.encoded, font.outline("a").area) == (build.font.encoded, build.font.outline("a").area)
    assert read("1000000000") == font
    refused(OpenTypeFont.read(tmp_path / "absent.ufo"), Reason.UNREADABLE)


def test_a_build_keeps_the_license_its_original_states() -> None:
    """The designer, license and embedding permission of an original reach the font and the UFO, where a person edits them."""
    with TTFont(BytesIO(draw_ttf({"a": (400, ((0, 0, 350, 500),))}))) as tables, BytesIO() as buffer:
        tables["OS/2"].fsType = 8
        for number, text in ((9, "A Designer"), (13, "Licensed to one press")):
            tables["name"].setName(text, number, 3, 1, 0x409)
        tables.save(buffer)
        original = settled(OpenTypeFont.of(buffer.getvalue()))
    build = settled(imported(original, NASKH).bind(Build.of))
    assert (build.font.info.embedding, build.font.info.names) == ((3,), {9: "A Designer", 13: "Licensed to one press"})
    assert (build.ufo.info.openTypeNameLicense, build.ufo.info.openTypeOS2Type) == ("Licensed to one press", [3])


def test_a_font_that_shaped_text_reaches_another_process() -> None:
    """A font in use copies as its contents, the way a worker process receives it, and shapes there as it did."""
    font = OpenTypeFont(data=draw_ttf({"a": (400, ((0, 0, 350, 500),))}))
    run = font.shaped("a")
    assert font.tables.keys()
    assert copy.deepcopy(font).shaped("a") == run


def test_a_family_shares_the_line_of_its_tallest_face() -> None:
    """A face takes the line of the family's tallest one and its greatest Windows extents, in its font and its UFO alike, its own heights kept."""
    data = draw_ttf({"x": (500, ((50, 0, 450, 512),))})
    build = settled(imported(OpenTypeFont(data=data), NASKH).bind(Build.of))
    tall, wide = (VerticalMetrics(ascender=ascender, descender=descender, win_ascent=win, win_descent=310) for ascender, descender, win in ((2920, -1280, 950), (900, -200, 3950)))
    moved = build.with_metrics(build.font.metrics.aligned((build.font.metrics, tall, wide)))
    metrics = moved.font.metrics
    assert (metrics.ascender, metrics.descender, metrics.win_ascent, metrics.x_height) == (2920, -1280, 3950, 512)
    assert (moved.ufo.info.ascender, moved.ufo.info.descender, moved.ufo.info.openTypeOS2WinAscent) == (2920, -1280, 3950)
    assert build.ufo.info.ascender == build.font.metrics.ascender


def test_feature_code_stays_within_offsets_and_moves_marks_after_attaching_them() -> None:
    """Feature code opens a subtable at the rule splitting a class of the rules before it and after each ligature, names a repeated class once, writes an exception as `ignore sub`, and moves marks after `mark` attached them."""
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
    ctx = (*(f"sub [uni0628 uni0644] {root}' {name} by {name};" for name in contexts), f"ignore sub uni0628 {root}' {root};")
    features = f"feature rlig {{ sub uni0644 uni0627 by uni0644_uni0627; sub uni0628 uni0627 by uni0628_uni0627; }} rlig;\nfeature calt {{ {' '.join(ctx)} }} calt;"
    data = draw_ttf(glyphs, features=features)
    build = settled(built(OpenTypeFont(data=data), NASKH))
    with StringIO(build.ufo.features.text) as source:
        statements = Parser(source, glyphNames=build.font.order).parse().statements
    lookups = tuple(block.statements for block in statements if isinstance(block, ast.LookupBlock))
    (contextual,) = (rules for rules in lookups if any(isinstance(rule, ast.IgnoreSubstStatement) for rule in rules))
    (ligatures,) = (rules for rules in lookups if any(isinstance(rule, ast.LigatureSubstStatement) for rule in rules))
    assert tuple(type(rule) for rule in contextual if isinstance(rule, ast.ChainContextSubstStatement | ast.SubtableStatement | ast.IgnoreSubstStatement)) == (
        *((ast.ChainContextSubstStatement,) * len(contexts)),
        ast.SubtableStatement,
        ast.IgnoreSubstStatement,
    )
    assert tuple(type(rule) for rule in ligatures if isinstance(rule, ast.LigatureSubstStatement | ast.SubtableStatement)) == (
        ast.LigatureSubstStatement,
        ast.SubtableStatement,
        ast.LigatureSubstStatement,
    )
    assert tuple(frozenset(rule.glyphSet()) for rule in contextual if isinstance(rule, ast.GlyphClassDefinition)) == (frozenset({"uni0628", "uni0644"}),)

    mark = next(block for block in statements if isinstance(block, ast.FeatureBlock) and block.name == "mark")
    positions = tuple(type(rule) for ref in mark.statements if isinstance(ref, ast.LookupReferenceStatement) for rule in ref.lookup.statements)
    assert positions.index(ast.MarkBasePosStatement) < positions.index(ast.ChainContextPosStatement)
