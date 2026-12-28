"""Fonts opened from any wrapper, and whole builds: equal bytes for equal inputs, their layout tables, the UFO beside them, ornament sets, and one line across a family."""

import copy
from io import BytesIO
from pathlib import Path
from string import ascii_letters

from fontTools.ttLib import TTFont
import pytest

from rasm.fonts.builds import Build, built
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

# --- [TESTS] ----------------------------------------------------------------------------

# --- [FONTS]


def test_font_contents_open_from_any_wrapper_and_refuse_what_is_no_font() -> None:
    """WOFF2 contents shape as the TrueType contents they wrap, empty text is an empty run, and no bytes, bytes of something else and a WOFF2 file cut short are refused."""
    font = settled(OpenTypeFont.of(draw_ttf({"a": (400, ((0, 0, 350, 500),)), "b": (450, ((0, 0, 400, 500),))})))
    unwrapped = settled(OpenTypeFont.of(font.woff2))
    assert (unwrapped.upem, unwrapped.encoded, unwrapped.shaped("ab")) == (font.upem, font.encoded, font.shaped("ab"))
    assert (font.shaped("ab").width, font.shaped("").glyphs) == (850.0, ())
    for contents in (b"", b"not a font", font.woff2[:-1]):
        refused(OpenTypeFont.of(contents), Reason.UNREADABLE)


def test_a_font_that_shaped_text_reaches_another_process() -> None:
    """A font in use copies as its contents, the way a worker process receives it, and shapes there as it did."""
    font = OpenTypeFont(data=draw_ttf({"a": (400, ((0, 0, 350, 500),))}))
    run = font.shaped("a")
    assert font.tables.keys()
    assert copy.deepcopy(font).shaped("a") == run


# --- [BUILDS]


def test_a_face_builds_to_equal_bytes_and_to_a_ufo_that_shapes_as_its_font(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """Two builds of one face are the same bytes. The UFO beside the font reads as an original of its own that sets the same marks on the same letters, and as the same bytes at any time once it states no date."""
    data, _ = probe_font(2, required=(0x0627, 0x0628))
    face = copy.replace(NASKH, coverage=Coverage(texts=Corpus(prose=frozendict(fa=("ببا",)))))
    build, again = (settled(built(OpenTypeFont(data=data), face)) for _ in range(2))
    assert build.font.data == again.font.data
    build.ufo.info.openTypeHeadCreated = None
    build.ufo.save(tmp_path / "Probe.ufo")

    def read(epoch: str, /) -> OpenTypeFont:
        monkeypatch.setenv("SOURCE_DATE_EPOCH", epoch)
        return settled(OpenTypeFont.read(tmp_path / "Probe.ufo"))

    font = read("0")
    assert font.shaped("بَبا").serialized == build.font.shaped("بَبا").serialized
    assert read("1000000000") == font
    refused(OpenTypeFont.read(tmp_path / "absent.ufo"), Reason.UNREADABLE)


def test_a_build_keeps_the_license_its_original_states() -> None:
    """The designer, license and embedding permission of an original reach the font and the UFO, where a person edits them."""
    with TTFont(BytesIO(draw_ttf({"a": (400, ((0, 0, 350, 500),))}))) as tables, BytesIO() as buffer:
        tables["OS/2"].fsType = 8
        for number, text in ((9, "A Designer"), (13, "Licensed to one press")):
            tables["name"].setName(text, number, 3, 1, 0x409)
        tables.save(buffer)
        original = OpenTypeFont(data=buffer.getvalue())
    build = settled(imported(original, NASKH).bind(Build.of))
    assert (build.font.info.embedding, build.font.info.names) == ((3,), {9: "A Designer", 13: "Licensed to one press"})
    assert (build.ufo.info.openTypeNameLicense, build.ufo.info.openTypeOS2Type) == ("Licensed to one press", [3])


def test_contextual_rules_over_one_class_share_a_subtable() -> None:
    """Dozens of rules after the same two letters and an exception after one of them compile to two subtables, as one for each rule passes the offsets a layout table can address."""
    before, root, after = ascii_letters[:2], ascii_letters[2], ascii_letters[2:]
    rules = " ".join(f"sub [{' '.join(before)}] {root}' {letter} by {letter};" for letter in after[1:])
    data = draw_ttf(dict.fromkeys(ascii_letters, (300, ((0, 0, 100, 100),))), features=f"feature calt {{ {rules} ignore sub {before[0]} {root}' {root}; }} calt;")
    lookups = settled(imported(OpenTypeFont(data=data), NASKH).bind(Build.of)).font.tables["GSUB"].table.LookupList.Lookup
    assert [len(lookup.SubTable) for lookup in lookups if lookup.LookupType == 6] == [2]


def test_an_ornament_set_keeps_its_characters_and_gives_each_new_drawing_one() -> None:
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
    font = settled(built(OpenTypeFont(data=data), OrnamentFace(family="Flora", style="Regular", first=0xE100))).font
    with TTFont(BytesIO(font.woff2)) as read:
        cmap = read.getBestCmap() or {}
        assert cmap.keys() == {0x0020, 0x00A0, 0xE050, 0xE100, 0xE101}
        assert cmap[0x0020] == cmap[0x00A0]
        assert read["hmtx"][cmap[0xE101]] == (400, -20)


def test_a_family_shares_the_line_of_its_tallest_face() -> None:
    """A face takes the line of the family's tallest one and its greatest Windows extents, in its font and its UFO alike, its own heights kept."""
    build = settled(imported(OpenTypeFont(data=draw_ttf({"x": (500, ((50, 0, 450, 512),))})), NASKH).bind(Build.of))
    tall, wide = (VerticalMetrics(ascender=ascender, descender=descender, win_ascent=win, win_descent=310) for ascender, descender, win in ((2920, -1280, 950), (900, -200, 3950)))
    moved = build.with_metrics(build.font.metrics.aligned((build.font.metrics, tall, wide)))
    metrics, info = moved.font.metrics, moved.ufo.info
    assert (metrics.ascender, metrics.descender, metrics.win_ascent, metrics.x_height) == (2920, -1280, 3950, 512)
    assert (info.ascender, info.descender, info.openTypeOS2WinAscent) == (2920, -1280, 3950)
    assert build.ufo.info.ascender == build.font.metrics.ascender
