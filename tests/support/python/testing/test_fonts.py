"""Tables of drawn fonts, as a case on a font takes them for what it stated."""

from io import BytesIO

from fontTools.ttLib import TTFont
from fontTools.ttLib.tables.otBase import BaseTable

from rasm.testing.fonts import draw_ttf, probe_font

# --- [OPERATIONS] -----------------------------------------------------------------------


def _features(font: TTFont, /) -> dict[str, tuple[BaseTable, ...]]:
    """The substitution subtables of each feature Arabic text turns on, the one script the font declares."""
    table = font["GSUB"].table
    (arabic,) = table.ScriptList.ScriptRecord
    assert arabic.ScriptTag == "arab"
    records = (table.FeatureList.FeatureRecord[index] for index in arabic.Script.DefaultLangSys.FeatureIndex)
    return {record.FeatureTag: tuple(subtable for index in record.Feature.LookupListIndex for subtable in table.LookupList.Lookup[index].SubTable) for record in records}


# --- [TESTS] ----------------------------------------------------------------------------


def test_a_drawn_face_holds_its_outline_metrics_and_names() -> None:
    """OpenType states one vertical extent in three tables and a bold face in two, and PostScript takes no space in a name."""
    data = draw_ttf({"A": (650, (((100, -40), (300, 700), (500, 0)),))}, family="Asymmetric Test", style="Bold", ascent=780, descent=-230)
    with TTFont(BytesIO(data), checkChecksums=2) as font:
        font.ensureDecompiled()
        assert (font.getBestCmap(), font.getGlyphOrder()) == ({65: "A"}, [".notdef", "A"])
        assert font["glyf"]["A"].coordinates[:] == [(100, -40), (300, 700), (500, 0)]
        assert font["hmtx"]["A"] == (650, 100)
        head, os2 = font["head"], vars(font["OS/2"])
        assert (head.xMin, head.yMin, head.xMax, head.yMax) == (100, -40, 500, 700)
        assert (font["hhea"].ascent, font["hhea"].descent) == (780, -230)
        assert (os2["sTypoAscender"], os2["sTypoDescender"], os2["usWinAscent"], os2["usWinDescent"]) == (780, -230, 780, 230)
        assert (os2["usWeightClass"], os2["fsSelection"], vars(head)["macStyle"]) == (700, 0b100000, 0b1)
        assert tuple(map(font["name"].getDebugName, (1, 2, 4, 6))) == ("Asymmetric Test", "Bold", "Asymmetric Test Bold", "AsymmetricTest-Bold")


def test_a_letter_keeps_its_own_glyph_for_one_selector_and_takes_another_for_the_next() -> None:
    """Emoji come as text and as a picture, by the selector after them."""
    glyphs = dict.fromkeys(("u1F441", "eye.text", "eye.emoji"), (400, ((40, 0, 360, 420),)))
    cmap = {0x1F441: "u1F441", 0xE000: "eye.text"}
    with TTFont(BytesIO(draw_ttf(glyphs, cmap=cmap, variations={(0x1F441, 0xFE0E): None, (0x1F441, 0xFE0F): "eye.emoji"}))) as font:
        assert font.getBestCmap() == cmap
        (sequences,) = (table for table in font["cmap"].tables if table.format == 14)
        assert sequences.uvsDict == {0xFE0E: [(0x1F441, None)], 0xFE0F: [(0x1F441, "eye.emoji")]}


def test_joining_forms_are_substituted_beside_the_features_a_case_writes() -> None:
    """A glyph drawn as `.init` of another stands for it at the start of a word, in the script the features declare."""
    glyphs = dict.fromkeys(("uni0628", "uni0628.alt", "uni0628.alt.init"), (400, ()))
    features = "# Arabic default\nlanguagesystem arab dflt;\nfeature salt { sub uni0628 by uni0628.alt; } salt;"
    with TTFont(BytesIO(draw_ttf(glyphs, features=features))) as font:
        assert {tag: [subtable.mapping for subtable in found] for tag, found in _features(font).items()} == {"init": [{"uni0628.alt": "uni0628.alt.init"}], "salt": [{"uni0628": "uni0628.alt"}]}


def test_a_probe_font_joins_the_letters_it_was_asked_for() -> None:
    """Lam before alef takes one glyph in each place of a word where the two can meet."""
    data, letters = probe_font(1, required=iter((0x0644, 0x0627, 0x0644)))
    assert letters == (0x0627, 0x0644)
    with TTFont(BytesIO(data)) as font:
        assert {code: name for code, name in (font.getBestCmap() or {}).items() if code in letters} == {0x0627: "uni0627", 0x0644: "uni0644"}
        found = _features(font)
        assert found.keys() == {"fina", "init", "medi", "rlig"}
        ligatures = sorted((lead, *rule.Component, rule.LigGlyph) for subtable in found["rlig"] for lead, rules in subtable.ligatures.items() for rule in rules)
        assert ligatures == [("uni0644", "uni0627", "uni0644_uni0627"), ("uni0644.init", "uni0627.fina", "uni0644_uni0627"), ("uni0644.medi", "uni0627.fina", "uni0644_uni0627")]
