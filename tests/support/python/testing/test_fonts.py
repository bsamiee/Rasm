"""TrueType fixture outlines, metrics, and substitutions."""

from io import BytesIO

from fontTools.ttLib import TTFont

from rasm.testing.fonts import draw_ttf, probe_font

# --- [TESTS] ----------------------------------------------------------------------------


def test_draw_ttf_serializes_outline_metrics_and_face_identity() -> None:
    """The compiled outline, metrics, and style describe the drawn face."""
    binary = draw_ttf({"A": (650, (((100, -40), (300, 700), (500, 0)),))}, family="Asymmetric Test", style="Bold", ascent=780, descent=-230)
    with TTFont(BytesIO(binary), checkChecksums=2) as font:
        font.ensureDecompiled()
        assert font.getBestCmap() == {65: "A"}
        assert font.getGlyphOrder() == [".notdef", "A"]
        assert font["glyf"]["A"].coordinates[:] == [(100, -40), (300, 700), (500, 0)]
        assert font["hmtx"]["A"] == (650, 100)
        assert (font["head"].xMin, font["head"].yMin, font["head"].xMax, font["head"].yMax) == (100, -40, 500, 700)
        assert (font["hhea"].ascent, font["hhea"].descent) == (780, -230)
        os2 = vars(font["OS/2"])
        assert (os2["sTypoAscender"], os2["sTypoDescender"], os2["usWinAscent"], os2["usWinDescent"]) == (780, -230, 780, 230)
        assert (os2["usWeightClass"], os2["fsSelection"], vars(font["head"])["macStyle"]) == (700, 0b100000, 0b1)
        assert tuple(map(font["name"].getDebugName, (1, 2, 4, 6))) == ("Asymmetric Test", "Bold", "Asymmetric Test Bold", "AsymmetricTest-Bold")


def test_draw_ttf_preserves_explicit_cmap_and_variation_sequences() -> None:
    """The font distinguishes default and substituted Unicode variations."""
    glyphs = dict.fromkeys(("A", "u1F441", "eye.text", "eye.emoji"), (400, ((40, 0, 360, 420),)))
    cmap = {0x1F441: "u1F441", 0xE000: "eye.text"}
    variations = {(0x1F441, 0xFE0E): None, (0x1F441, 0xFE0F): "eye.emoji"}
    binary = draw_ttf(glyphs, cmap=cmap, variations=variations)
    assert binary == draw_ttf(glyphs, cmap=dict(reversed(cmap.items())), variations=dict(reversed(variations.items())))
    with TTFont(BytesIO(binary)) as font:
        assert font.getBestCmap() == cmap
        subtables = {(table.platformID, table.platEncID): table for table in font["cmap"].tables}
        assert subtables[3, 1].cmap == {0xE000: "eye.text"}
        assert subtables[0, 5].format == 14
        assert subtables[0, 5].uvsDict == {0xFE0E: [(0x1F441, None)], 0xFE0F: [(0x1F441, "eye.emoji")]}
    with TTFont(BytesIO(draw_ttf(glyphs, cmap={}))) as font:
        assert font.getBestCmap() == {}


def test_draw_ttf_registers_position_substitutions_for_the_declared_script() -> None:
    """The compiled Arabic script registers automatic forms beside custom substitutions."""
    glyphs = dict.fromkeys(("uni0628", "uni0628.alt", "uni0628.alt.init"), (400, ()))
    features = "# Arabic default\nlanguagesystem arab dflt;\nfeature salt { sub uni0628 by uni0628.alt; } salt;"
    with TTFont(BytesIO(draw_ttf(glyphs, features=features))) as font:
        table = font["GSUB"].table
        (arabic,) = table.ScriptList.ScriptRecord
        assert arabic.ScriptTag == "arab"
        registered = {table.FeatureList.FeatureRecord[index].FeatureTag: table.FeatureList.FeatureRecord[index].Feature for index in arabic.Script.DefaultLangSys.FeatureIndex}
        assert set(registered) == {"init", "salt"}
        (lookup,) = registered["init"].LookupListIndex
        assert table.LookupList.Lookup[lookup].SubTable[0].mapping == {"uni0628.alt": "uni0628.alt.init"}


def test_probe_font_keeps_required_letters_and_layout_features() -> None:
    """Required script letters map through cmap and the ligature substitutes their ordered glyphs."""
    data, joining, codes = probe_font(1, with_features=True, required=iter((0x0644, 0x0627, 0x0644)))
    assert codes == (0x0627, 0x0644)
    assert joining[0x0627] == ("R", "ALEF")
    assert joining[0x0644] == ("D", "LAM")
    with TTFont(BytesIO(data)) as font:
        cmap = font.getBestCmap()
        assert cmap is not None
        assert (cmap[0x0627], cmap[0x0644]) == ("uni0627", "uni0644")
        substitutions = font["GSUB"].table
        (arabic,) = substitutions.ScriptList.ScriptRecord
        assert arabic.ScriptTag == "arab"
        features = {record.FeatureTag: record.Feature for index in arabic.Script.DefaultLangSys.FeatureIndex for record in (substitutions.FeatureList.FeatureRecord[index],)}
        assert set(features) == {"fina", "init", "medi", "rlig"}
        ligatures = {
            (lead, *ligature.Component): ligature.LigGlyph
            for index in features["rlig"].LookupListIndex
            for subtable in substitutions.LookupList.Lookup[index].SubTable
            for lead, rules in subtable.ligatures.items()
            for ligature in rules
        }
        assert ligatures == dict.fromkeys((("uni0644", "uni0627"), ("uni0644.init", "uni0627.fina"), ("uni0644.medi", "uni0627.fina")), "uni0644_uni0627")
