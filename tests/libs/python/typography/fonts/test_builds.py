"""Fonts read and shaped, the runs a corpus gives, and whole builds: equal bytes for equal inputs, their layout tables, the UFO beside them, ornament sets, and one line across a family."""

import copy
from functools import partial
from io import BytesIO
from pathlib import Path
from string import ascii_letters

from fontTools.ttLib import TTFont
import pytest

from rasm.fonts.builds import Build
from rasm.fonts.corpora import Corpus
from rasm.fonts.faces import Face, OrnamentFace
from rasm.fonts.opentype import OpenTypeFont, VerticalMetrics
from rasm.fonts.scripts.languages import Coverage
from rasm.fonts.sources.importing import imported
from rasm.fonts.sources.outlines import Box
from rasm.testing.fonts import draw_ttf, probe_font
from rasm.testing.outcomes import settled

# --- [VALUES] ---------------------------------------------------------------------------

NASKH = Face(family="Probe", style="Regular", coverage=Coverage(texts=Corpus(prose=frozendict(fa=()))))

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="module")
def spelled() -> tuple[bytes, tuple[str, ...]]:
    """Returns a probe font and runs covering every letter and medial lam-alef shaping."""
    data, codes = probe_font(22)
    return data, ("سلام", *("".join(map(chr, codes[start : start + 5])) for start in range(len(codes))))


# --- [TESTS] ----------------------------------------------------------------------------

# --- [SHAPING]


def test_a_font_shapes_alike_from_its_bytes_its_tables_and_its_woff2() -> None:
    """Bytes, fontTools tables and WOFF2 contents of one font each open to the same characters, glyphs and shaping, and empty text produces an empty run."""
    data = draw_ttf({"a": (400, ((0, 0, 350, 500),)), "b": (450, ((0, 0, 400, 500),))})
    font = settled(OpenTypeFont.of(data))
    run, empty = map(font.shaped, ("ab", ""))
    with TTFont(BytesIO(data)) as tables:
        wrapped = (OpenTypeFont.of_tables(tables), settled(OpenTypeFont.of(font.woff2)))
    assert [(held.upem, held.order, held.encoded, held.shaped("ab")) for held in wrapped] == [(font.upem, font.order, font.encoded, run)] * 2
    assert (run.width, len(run.clusters)) == (850.0, 2)
    assert (empty.glyphs, empty.serialized) == ((), "")


def test_corpus_derives_languages_lines_zwj_forms_pairs_and_isolated_mark_word_runs() -> None:
    """A corpus shapes under each language and the default one, keeps each line once, opens a letter's four forms by joiners, pairs letters in order, and keeps a word of marks between its neighbours."""
    filled = Corpus(prose=frozendict(fa=("اب", "اب"), ar=("با",)), words=("\u0627 \u064e ب",), letters=(0x0628, 0x062A))
    assert filled.languages == ("fa", "ar", None)
    assert filled.plain == ("اب", "اب", "با")
    assert filled.lines == ("اب", "با", "\u0627 \u064e ب")
    assert Corpus.forms(0x0628, "\u064e") == ("ب\u064e", "ب\u064e\u200d", "\u200dب\u064e\u200d", "\u200dب\u064e")
    assert filled.pairs() == ("بب", "بت", "تب", "تت")
    assert filled.word_runs == ("\u0627", "\u0627 \u064e \u0628", "\u0628")


@pytest.mark.limit_memory("16 MB")
def test_repeated_shaping_is_deterministic_within_memory_budget(spelled: tuple[bytes, tuple[str, ...]]) -> None:
    """Repeated runs through a warm font produce identical shaping within the peak memory budget."""
    data, texts = spelled
    shaped = partial(OpenTypeFont(data=data).shaped, language="fa")
    expected = tuple(map(shaped, texts))
    assert all(tuple(map(shaped, texts)) == expected for _ in range(50))


def test_a_font_that_shaped_text_reaches_another_process() -> None:
    """A font in use copies as its contents, the way a worker process receives it, and shapes there as it did."""
    font = OpenTypeFont(data=draw_ttf({"a": (400, ((0, 0, 350, 500),))}))
    run = font.shaped("a")
    assert font.tables.keys()
    assert copy.deepcopy(font).shaped("a") == run


# --- [CONSTRUCTION]


def test_an_ornament_set_builds_to_a_font_its_woff2_reads_back() -> None:
    """A set of one rosette and a space maps the space, the no-break space beside it and the rosette, draws the rosette where the original does, and states its axis values."""
    data = draw_ttf({"space": (300, ()), "rosette": (400, ((40, 0, 360, 400),))}, cmap={0x0020: "space", 0xE000: "rosette"})
    font = settled(Build.from_font(OpenTypeFont(data=data), OrnamentFace(family="Flora", style="Regular"))).font
    assert font.outline(font.encoded[0xE000]).bounds == Box(40, 0, 360, 400)
    with TTFont(BytesIO(font.woff2)) as read:
        cmap = read.getBestCmap() or {}
        assert (read.flavor, tuple(read.getGlyphOrder())) == ("woff2", font.order)
        assert cmap.keys() == {0x0020, 0x00A0, 0xE000}
        assert cmap[0x0020] == cmap[0x00A0]
        assert "STAT" in read


def test_a_face_builds_to_equal_bytes_and_to_a_ufo_that_shapes_as_its_font(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """Two builds of one face are the same bytes, with its glyph classes and mark positions. The UFO beside the font reads as an original of its own that sets the same marks on the same letters, and as the same bytes at any time once it states no date."""
    data, _ = probe_font(2, required=(0x0627, 0x0628))
    face = copy.replace(NASKH, coverage=Coverage(texts=Corpus(prose=frozendict(fa=("ببا",)))))
    build, again = (settled(Build.from_font(OpenTypeFont(data=data), face)) for _ in range(2))
    assert build.font.data == again.font.data
    assert {"GDEF", "GPOS"} <= set(build.font.tables.keys())
    build.ufo.info.openTypeHeadCreated = None
    build.ufo.save(tmp_path / "Probe.ufo")

    def read(epoch: str, /) -> OpenTypeFont:
        monkeypatch.setenv("SOURCE_DATE_EPOCH", epoch)
        return settled(OpenTypeFont.read(tmp_path / "Probe.ufo"))

    font = read("0")
    assert font.shaped("بَبا").serialized == build.font.shaped("بَبا").serialized
    assert read("1000000000") == font


def test_a_build_keeps_the_license_its_original_states() -> None:
    """The designer, license and embedding permission of an original reach the font and the UFO, where a person edits them."""
    with TTFont(BytesIO(draw_ttf({"a": (400, ((0, 0, 350, 500),))}))) as tables, BytesIO() as buffer:
        vars(tables["OS/2"])["fsType"] = 8
        for number, text in ((9, "A Designer"), (13, "Licensed to one press")):
            tables["name"].setName(text, number, 3, 1, 0x409)
        tables.save(buffer)
        original = OpenTypeFont(data=buffer.getvalue())
    build = settled(imported(original, NASKH).bind(Build.of))
    assert (build.font.info.embedding, build.font.info.names) == ((3,), frozendict({9: "A Designer", 13: "Licensed to one press"}))
    assert (build.ufo.info.openTypeNameLicense, build.ufo.info.openTypeOS2Type) == ("Licensed to one press", [3])


def test_contextual_rules_over_one_class_share_a_subtable() -> None:
    """Dozens of rules after the same two letters and an exception after one of them compile to two subtables, as one for each rule passes the offsets a layout table can address."""
    before, root, after = ascii_letters[:2], ascii_letters[2], ascii_letters[2:]
    rules = " ".join(f"sub [{' '.join(before)}] {root}' {letter} by {letter};" for letter in after[1:])
    data = draw_ttf(dict.fromkeys(ascii_letters, (300, ((0, 0, 100, 100),))), features=f"feature calt {{ {rules} ignore sub {before[0]} {root}' {root}; }} calt;")
    lookups = settled(imported(OpenTypeFont(data=data), NASKH).bind(Build.of)).font.tables["GSUB"].table.LookupList.Lookup
    assert [len(lookup.SubTable) for lookup in lookups if lookup.LookupType == 6] == [2]


def test_ornaments_deduplicates_shapes_keeps_tiles_drops_text_and_adds_nbsp() -> None:
    """A set maps the space, the no-break space beside it, the Private Use character a drawing had, and the next free ones for the rest, a copy merged, a letter dropped, and a tile left at its own advance past its edges."""
    glyphs = {
        "space": (300, ()),
        "A": (500, ((50, 0, 450, 600),)),
        "copy": (400, ((0, 0, 200, 200),)),
        "rosette": (400, ((50, 50, 250, 250),)),
        "bar": (400, ((20, 0, 320, 100),)),
        "tile": (400, ((-20, 0, 420, 400),)),
    }
    data = draw_ttf(glyphs, cmap={0x0020: "space", 0x0041: "A", 0xE050: "rosette"})
    font = settled(Build.from_font(OpenTypeFont(data=data), OrnamentFace(family="Flora", style="Regular", first=0xE100))).font
    assert font.encoded.keys() == {0x0020, 0x00A0, 0xE050, 0xE100, 0xE101}
    assert font.encoded[0x0020] == font.encoded[0x00A0]
    assert (font.shaped(" ").width, font.shaped("\ue101").width) == (217.0, 400.0)
    assert font.outline(font.encoded[0xE101]).bounds == Box(-20, 0, 420, 400)


def test_a_family_shares_the_line_of_its_tallest_face() -> None:
    """A face takes the line of the family's tallest one and its greatest Windows extents, in its font and its UFO alike, its own heights kept."""
    build = settled(imported(OpenTypeFont(data=draw_ttf({"x": (500, ((50, 0, 450, 512),))})), NASKH).bind(Build.of))
    tall, wide = VerticalMetrics(ascender=2920, descender=-1280, win_ascent=950, win_descent=1310), VerticalMetrics(ascender=900, descender=-200, win_ascent=3950, win_descent=310)
    moved = build.with_metrics(build.font.metrics.aligned((build.font.metrics, tall, wide)))
    metrics, info = moved.font.metrics, moved.ufo.info
    assert (metrics.ascender, metrics.descender, metrics.win_ascent, metrics.win_descent, metrics.x_height) == (2920, -1280, 3950, 1310, 512)
    assert (info.ascender, info.descender, info.openTypeOS2WinAscent, info.openTypeOS2WinDescent) == (2920, -1280, 3950, 1310)
    assert build.ufo.info.ascender == build.font.metrics.ascender
