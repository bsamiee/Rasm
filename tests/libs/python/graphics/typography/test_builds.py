"""Fonts read and shaped, corpora and shaping approvals, and whole builds: equal bytes for equal inputs, their layout and feature code, WOFF2, UFO originals, and one line across a family."""

from functools import partial
from io import BytesIO, StringIO
from pathlib import Path

from fontTools.feaLib import ast
from fontTools.feaLib.parser import Parser
from fontTools.pens.boundsPen import BoundsPen
from fontTools.ttLib import TTFont
import msgspec
import pytest

from rasm.records.faults import Reason
from rasm.testing.fonts import draw_ttf, probe_font
from rasm.testing.outcomes import refused, settled
from rasm.typography.approvals import ShapingTests
from rasm.typography.builds import built, compiled
from rasm.typography.compiled import CompiledFont
from rasm.typography.corpora import Corpus
from rasm.typography.faces import Face, OrnamentFace
from rasm.typography.metrics import VerticalMetrics
from rasm.typography.sources.importing import imported

# --- [VALUES] ---------------------------------------------------------------------------

NASKH = Face(family="Probe", style="Regular")
BEH = {"uni0628": (600, ((0, 0, 600, 150), (265, -200, 335, -130)))}

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="module")
def spelled() -> tuple[bytes, tuple[str, ...]]:
    """Returns a probe font and runs covering every letter and medial lam-alef shaping."""
    data, _, codes = probe_font(22, with_features=True)
    return data, ("سلام", *("".join(map(chr, codes[start : start + 5])) for start in range(len(codes))))


# --- [TESTS] ----------------------------------------------------------------------------

# --- [SHAPING]


def test_font_contents_open_from_any_wrapper_and_refuse_what_is_no_font() -> None:
    """WOFF2 contents shape as the TrueType contents they wrap, bytes holding no font are refused, and empty text is an empty run."""
    refused(CompiledFont.of(b"not a font"), Reason.UNREADABLE)
    font = settled(CompiledFont.of(draw_ttf({"a": (400, ((0, 0, 350, 500),)), "b": (450, ((0, 0, 400, 500),))})))
    run, empty = font.shaped("ab"), font.shaped("")
    unwrapped = settled(CompiledFont.of(font.woff2))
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


def test_approved_shaping_finds_changed_advances_and_forbidden_glyphs(corpus: Corpus) -> None:
    """Approved tests read back from their JSON, pass on the font they were recorded from, and find the line whose advance changed and the missing glyph a font without a letter shapes to."""
    refused(ShapingTests.decoded(b"{bad"), Reason.INVALID)
    glyphs = {"a": (400, ((0, 0, 350, 500),)), "b": (450, ((0, 0, 400, 500),))}
    base, altered, missing = (CompiledFont(data=draw_ttf(held)) for held in (glyphs, glyphs | {"a": (500, glyphs["a"][1])}, {"a": glyphs["a"]}))

    approved = ShapingTests.of(base, msgspec.structs.replace(corpus, prose=frozendict(fa=("ab",))))
    assert approved.encoded.endswith(b"\n")
    assert settled(ShapingTests.decoded(approved.encoded)) == approved
    assert not approved.regressions(base)
    assert {subject for subject, _, _ in approved.regressions(altered)} == {"ab"}
    assert any(bound == "no forbidden glyph" for _, _, bound in approved.regressions(missing))


@pytest.mark.limit_memory("16 MB")
def test_repeated_shaping_is_deterministic_within_memory_budget(spelled: tuple[bytes, tuple[str, ...]]) -> None:
    """Repeated runs through a warm font produce identical shaping within the peak memory budget."""
    data, texts = spelled
    shaped = partial(CompiledFont(data=data).shaped, language="fa")
    expected = tuple(map(shaped, texts))
    assert all(tuple(map(shaped, texts)) == expected for _ in range(50))


# --- [CONSTRUCTION]


def test_an_ornament_set_builds_to_a_font_its_woff2_reads_back(corpus: Corpus) -> None:
    """A set of one rosette and a space maps the space, the no-break space beside it and the rosette, draws the rosette where the original does, and states its axis values."""
    data = draw_ttf({"space": (300, ()), "rosette": (400, ((40, 0, 360, 400),))}, cmap={0x0020: "space", 0xE000: "rosette"})
    font = settled(built(CompiledFont(data=data), OrnamentFace(family="Flora", style="Regular"), corpus=corpus)).font
    with TTFont(BytesIO(font.woff2)) as read:
        cmap, glyphs = read.getBestCmap(), read.getGlyphSet()
        assert cmap is not None
        assert set(cmap) == {0x0020, 0x00A0, 0xE000}
        assert cmap[0x0020] == cmap[0x00A0]
        bounds = BoundsPen(glyphs)
        glyphs[cmap[0xE000]].draw(bounds)
        assert bounds.bounds == (40, 0, 360, 400)
        assert "STAT" in read


def test_equal_inputs_build_equal_text_fonts_with_their_marks_attached(corpus: Corpus) -> None:
    """Two builds of one face are the same bytes, and the font holds glyph classes and mark positions the UFO states as feature code."""
    data, _, _ = probe_font(2, with_features=True, required=(0x0627, 0x0628))
    one, two = (settled(built(CompiledFont(data=data), NASKH, corpus=msgspec.structs.replace(corpus, prose=frozendict(fa=("ببا",))))) for _ in range(2))
    assert one.font.data == two.font.data
    assert {"GDEF", "GPOS"} <= set(one.font.tables.keys())
    assert "feature mark" in one.ufo.features.text


def test_a_ufo_builds_as_the_font_compiled_from_it(corpus: Corpus, tmp_path: Path) -> None:
    """The UFO a build writes reads as an original of its own, with the characters and drawings of the font built beside it."""
    data = draw_ttf({"a": (400, ((0, 0, 350, 500),)), "b": (450, ((0, 0, 400, 500),))})
    build = settled(compiled(settled(imported(CompiledFont(data=data), NASKH)), corpus=corpus))
    build.ufo.save(tmp_path / "Probe.ufo")
    read = settled(CompiledFont.read(tmp_path / "Probe.ufo"))
    assert (read.encoded, read.outline("a").area) == (build.font.encoded, build.font.outline("a").area)
    refused(CompiledFont.read(tmp_path / "absent.ufo"), Reason.UNREADABLE)


def test_a_family_shares_the_line_of_its_tallest_face(corpus: Corpus) -> None:
    """A face takes the line of the family's tallest one and its greatest Windows extents, in its font and its UFO alike, its own heights kept."""
    data = draw_ttf({"x": (500, ((50, 0, 450, 512),))})
    build = settled(compiled(settled(imported(CompiledFont(data=data), NASKH)), corpus=corpus))
    tall, wide = (VerticalMetrics(ascender=ascender, descender=descender, win_ascent=win, win_descent=310) for ascender, descender, win in ((2920, -1280, 950), (900, -200, 3950)))
    moved = build.remetered(build.font.metrics.aligned((build.font.metrics, tall, wide)))
    metrics = moved.font.metrics
    assert (metrics.ascender, metrics.descender, metrics.win_ascent, metrics.x_height) == (2920, -1280, 3950, 512)
    assert (moved.ufo.info.ascender, moved.ufo.info.descender, moved.ufo.info.openTypeOS2WinAscent) == (2920, -1280, 3950)
    assert build.ufo.info.ascender == build.font.metrics.ascender


def test_feature_code_stays_within_offsets_and_moves_marks_after_attaching_them(corpus: Corpus) -> None:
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
    build = settled(built(CompiledFont(data=data), NASKH, corpus=corpus))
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
