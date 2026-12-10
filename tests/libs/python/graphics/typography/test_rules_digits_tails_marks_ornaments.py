"""Perso-Arabic and ornament drawing rules: `Digits`, `Tails`, `Marks`, `QuranicMarks`, `WordSigns`, `Joins`, `Scale`, and `Ornaments`."""

import functools

import msgspec
import pytest

from rasm_records import Reason
from rasm_testing import refused, settled
from rasm_typography import (
    Advance,
    Anchor,
    area,
    Binary,
    Contextual,
    Corpus,
    Digits,
    Face,
    imported,
    Joining,
    Joins,
    Marks,
    Ornament,
    OrnamentFace,
    Ornaments,
    perimeter,
    pieces,
    planned,
    Point,
    QuranicMarks,
    Scale,
    Single,
    Source,
    Space,
    Tails,
    TextNaskh,
    Values,
    WordSigns,
)

# --- [CONSTANTS] ------------------------------------------------------------------------

NASKH = Face(family="Probe", style="Regular", genre=TextNaskh())

# --- [OPERATIONS] -----------------------------------------------------------------------


def _box(source: Source, name: str, /) -> tuple[float, float, float, float]:
    bounds = source.bounds(name)
    assert bounds is not None, name
    return bounds


# --- [DIGITS]


def test_digits_shares_persian_drawings_restrokes_outlier_scales_zero_and_emits_tnum_pnum(font: functools.partial[bytes], rebuilt: functools.partial[Source]) -> None:
    """Shared decimal values take Persian drawings, stroke outliers move toward median pen, zero scales to `zero * stem.height`, and tabular/proportional alternates wire `tnum`/`pnum`."""
    glyphs = {
        "uni0627": (300, ((100, 0, 200, 700),)),
        "uni06F0": (400, ((100, 100, 300, 300),)),
        "uni06F1": (500, ((200, 0, 300, 600),)),
        "uni06F2": (500, ((240, 0, 260, 600),)),
        "uni06F3": (600, ((50, 0, 550, 120), (50, 0, 170, 600))),
        "uni06F4": (500, ((100, 0, 220, 600), (100, 300, 420, 420))),
        "uni0660": (400, ((50, 50, 350, 350),)),
        "uni0661": (500, ((50, 0, 450, 600),)),
        "uni0664": (500, ((100, 0, 400, 120), (280, 0, 400, 600))),
    }
    cmap = {0x0627: "uni0627", 0x06F0: "uni06F0", 0x06F1: "uni06F1", 0x06F2: "uni06F2", 0x06F3: "uni06F3", 0x06F4: "uni06F4", 0x0660: "uni0660", 0x0661: "uni0661", 0x0664: "uni0664"}
    face = Face(family="Probe", style="Regular", genre=TextNaskh(), values=Values(zero=0.30, digit_advance=Advance.TABULAR))
    data = font(glyphs, cmap)
    before = settled(imported(data, face, frozendict()))
    after = rebuilt(face, data, Digits)

    assert area(after.drawn("uni0661").contours) == pytest.approx(area(after.drawn("uni06F1").contours), rel=1e-3)
    assert area(after.drawn("uni0664").contours) != pytest.approx(area(after.drawn("uni06F4").contours), rel=1e-2)

    stroke_before = 2 * area(before.drawn("uni06F2").contours) / perimeter(before.drawn("uni06F2").contours)
    stroke_after = 2 * area(after.drawn("uni06F2").contours) / perimeter(after.drawn("uni06F2").contours)
    assert stroke_after > stroke_before * 2.0

    zero_box = _box(after, "uni06F0")
    assert zero_box[2] - zero_box[0] == pytest.approx(210.0, abs=2.0)

    digit_names = tuple(name for name in cmap.values() if name != "uni0627")
    assert len({round(after.named[name].advance, 2) for name in digit_names}) == 1
    assert all(f"{name}.pnum" in after.named for name in digit_names)
    singles = {tag: lookup.mapping for lookup in after.lookups if isinstance(lookup, Single) for tag in lookup.features}
    assert singles["pnum"]["uni06F1"] == "uni06F1.pnum"
    assert singles["tnum"]["uni06F1.pnum"] == "uni06F1"


def test_digits_proportional_mode_prunes_stale_digit_mappings_and_keeps_other_features(font: functools.partial[bytes], rebuilt: functools.partial[Source]) -> None:
    """Proportional default mode sets distinct widths with uniform `.tnum` alternates and preserves unrelated feature tags sharing a prior lookup."""
    glyphs = {
        "uni0627": (300, ((100, 0, 200, 700),)),
        "uni06F1": (500, ((200, 0, 280, 600),)),
        "uni06F3": (600, ((50, 0, 550, 120), (50, 0, 170, 600))),
        "uni06F1.old": (500, ((200, 0, 280, 600),)),
        "A": (500, ((50, 0, 450, 600),)),
        "B": (500, ((50, 0, 450, 600),)),
    }
    features = "lookup shared { sub uni06F1 by uni06F1.old; sub A by B; } shared;\nfeature tnum { lookup shared; } tnum;\nfeature ss01 { lookup shared; } ss01;"
    face = Face(family="Probe", style="Regular", genre=TextNaskh(), values=Values(digit_advance=Advance.PROPORTIONAL))
    after = rebuilt(face, font(glyphs, {0x0627: "uni0627", 0x06F1: "uni06F1", 0x06F3: "uni06F3", 0x0041: "A", 0x0042: "B"}, features), Digits)

    assert after.named["uni06F1"].advance < after.named["uni06F3"].advance
    assert after.named["uni06F1.tnum"].advance == pytest.approx(after.named["uni06F3.tnum"].advance)
    assert any(isinstance(lookup, Single) and "ss01" in lookup.features and lookup.mapping.get("A") == "B" for lookup in after.lookups)
    tnum_maps = [lookup.mapping for lookup in after.lookups if isinstance(lookup, Single) and "tnum" in lookup.features]
    assert not any(mapping.get("uni06F1") == "uni06F1.old" for mapping in tnum_maps)
    assert any(mapping.get("uni06F1") == "uni06F1.tnum" for mapping in tnum_maps)


# --- [TAILS]


def test_tails_compresses_long_final_tail_shifts_dots_and_anchors_and_skips_short_or_initial(font: functools.partial[bytes], corpus: Corpus) -> None:
    """`Tails` shortens only final/isolated tail-group letters past `length * stem.height`, shifting dots and anchors proportionally while leaving short, initial, and non-tail glyphs unchanged."""
    glyphs = {
        "uni0627": (300, ((100, 0, 200, 700),)),
        "uni0627.fina": (1200, ((0, 0, 1200, 120),)),
        "uni0628": (500, ((0, 0, 500, 120), (210, -200, 280, -130))),
        "uni0628.init": (1200, ((0, 0, 1200, 120), (500, -200, 570, -130))),
        "uni0628.fina": (1200, ((0, 0, 1200, 120), (1080, 120, 1200, 300), (500, -200, 570, -130))),
    }
    features = "feature init { sub uni0628 by uni0628.init; } init;\nfeature fina { sub uni0627 by uni0627.fina; sub uni0628 by uni0628.fina; } fina;"
    joinings = frozendict({0x0627: (Joining.RIGHT, "ALEF"), 0x0628: (Joining.DUAL, "BEH")})
    face = Face(family="Probe", style="Regular", genre=TextNaskh(), values=Values(tail=1.0))
    data = font(glyphs, {0x0627: "uni0627", 0x0628: "uni0628"}, features)
    loaded = settled(imported(data, face, joinings))
    anchored = loaded.replaced(msgspec.structs.replace(loaded.named["uni0628.fina"], anchors=(Anchor(name="top", x=600.0, y=350.0),)))
    rule = next(item for item in planned(face) if isinstance(item, Tails))
    after = settled(rule.applied(anchored, original=Binary(data=data), corpus=corpus, joinings=joinings))

    before_box, after_box = _box(anchored, "uni0628.fina"), _box(after, "uni0628.fina")
    cut = (before_box[2] - before_box[0]) - (after_box[2] - after_box[0])
    assert cut > 100.0
    assert after.named["uni0628.fina"].advance == pytest.approx(1200.0 - cut, abs=1.0)
    assert len(pieces(after.drawn("uni0628.fina").contours)) == 2
    (anchor_after,) = after.named["uni0628.fina"].anchor("top").to_list()
    assert anchor_after.x < 600.0
    assert after.bounds("uni0628") == anchored.bounds("uni0628")
    assert after.bounds("uni0628.init") == anchored.bounds("uni0628.init")
    assert after.bounds("uni0627.fina") == anchored.bounds("uni0627.fina")


# --- [MARKS_QURANIC_AND_WORDSIGNS]


def test_marks_synthesizes_all_eight_recipes_opens_narrow_ring_and_refuses_missing_stem(font: functools.partial[bytes], corpus: Corpus) -> None:
    """`Marks` builds every missing recipe mark (`BAR`, `DOUBLED`, `HEAD`, `HEADS`, `TEETH`, `RING`, `STEM`, `DOTS`), widens narrow ring counters, and refuses a stem-less face with `Reason.ABSENT`."""
    glyphs = {
        "uni0627": (300, ((100, 0, 200, 700),)),
        "uni0628": (600, ((0, 0, 600, 150), (265, -200, 335, -130))),
        "uni0648": (400, ((100, 100, 300, 350),)),
        "uni0633": (600, ((0, 0, 600, 200),)),
        "uni0633.medi": (600, ((0, 0, 600, 120), (50, 120, 150, 300), (250, 120, 350, 300), (450, 120, 550, 300))),
        "uni064E": (0, ((-80, 0, 80, 60),)),
        "uni0652": (0, ((-100, 0, 100, 200),)),
    }
    cmap = {0x0627: "uni0627", 0x0628: "uni0628", 0x0648: "uni0648", 0x0633: "uni0633", 0x064E: "uni064E", 0x0652: "uni0652"}
    face = Face(family="Probe", style="Regular", genre=TextNaskh(), values=Values(ring_open=0.5))
    data = font(glyphs, cmap, "feature medi { sub uni0633 by uni0633.medi; } medi;")
    loaded = settled(imported(data, face, frozendict()))
    narrow_ring = (
        (Point(x=-100.0, y=0.0), Point(x=100.0, y=0.0), Point(x=100.0, y=200.0), Point(x=-100.0, y=200.0)),
        (Point(x=-10.0, y=90.0), Point(x=-10.0, y=110.0), Point(x=10.0, y=110.0), Point(x=10.0, y=90.0)),
    )
    seeded = loaded.replaced(msgspec.structs.replace(loaded.named["uni0652"], contours=narrow_ring))
    rule = next(item for item in planned(face) if isinstance(item, Marks))
    after = settled(rule.applied(seeded, original=Binary(data=data), corpus=corpus, joinings=frozendict()))

    synthesized = ("uni0650", "uni064B", "uni064F", "uni064C", "uni0651", "uni06DF", "uni0670", "uni06DB")
    assert all(name in after.named and after.named[name].advance == 0.0 and after.drawn(name).contours for name in synthesized)
    assert len(pieces(after.drawn("uni064B").contours)) == 2
    assert len(pieces(after.drawn("uni06DB").contours)) == 3
    small_box, full_box = _box(after, "uni06DF"), _box(after, "uni0652")
    assert small_box[3] - small_box[1] < full_box[3] - full_box[1]

    inner = min(after.drawn("uni0652").contours, key=lambda contour: max(pt.x for pt in contour) - min(pt.x for pt in contour))
    assert max(pt.x for pt in inner) - min(pt.x for pt in inner) > 20.0

    no_stem = font({"uni0628": glyphs["uni0628"]}, {0x0628: "uni0628"})
    refused(rule.applied(settled(imported(no_stem, face, frozendict())), original=Binary(data=no_stem), corpus=corpus, joinings=frozendict()), Reason.ABSENT)


def test_quranic_marks_synthesizes_small_letters_thickens_hairlines_and_composes_iqlab(font: functools.partial[bytes], corpus: Corpus) -> None:
    """`QuranicMarks` builds small letter marks from Unicode names, thickens thin hairlines, and emits side-matched `ccmp` tanwin-before-iqlab reductions."""
    glyphs = {
        "uni0627": (300, ((100, 0, 200, 700),)),
        "uni0633": (500, ((0, 0, 500, 150), (0, 150, 100, 350), (200, 150, 300, 350))),
        "uni0646": (400, ((50, 0, 350, 250),)),
        "uni064E": (0, ((-80, 0, 80, 80),)),
        "uni0650": (0, ((-80, -80, 80, 0),)),
        "uni064B": (0, ((-80, 0, 80, 80), (-80, 120, 80, 200))),
        "uni064D": (0, ((-80, -80, 80, 0), (-80, -200, 80, -120))),
        "uni06E2": (0, ((-50, 0, 50, 100),)),
        "uni06ED": (0, ((-50, -100, 50, 0),)),
        "uni06DD": (500, ((240, 0, 252, 500),)),
    }
    cmap = {code: f"uni{code:04X}" for code in (0x0627, 0x0633, 0x0646, 0x064E, 0x0650, 0x064B, 0x064D, 0x06E2, 0x06ED, 0x06DD)}
    data = font(glyphs, cmap)
    before = settled(imported(data, NASKH, frozendict()))
    rule = QuranicMarks(codes=frozenset({0x06DC, 0x06E8}), script=NASKH.genre.script)
    after = settled(rule.applied(before, original=Binary(data=data), corpus=corpus, joinings=frozendict()))

    assert all(name in after.named and after.named[name].advance == 0.0 and after.drawn(name).contours for name in ("uni06DC", "uni06E8"))
    assert area(after.drawn("uni06DD").contours) > area(before.drawn("uni06DD").contours)

    ccmp = next(lookup for lookup in after.lookups if isinstance(lookup, Contextual) and "ccmp" in lookup.features)
    pairs = {(chain.input[0][0][0], chain.lookahead[0][0], single.mapping[chain.input[0][0][0]]) for chain in ccmp.rules for single in chain.input[0][1] if isinstance(single, Single)}
    assert pairs == {("uni064B", "uni06E2", "uni064E"), ("uni064D", "uni06ED", "uni0650")}


def test_word_signs_stacks_multi_row_signs_keeps_existing_and_refuses_missing_stem(font: functools.partial[bytes], corpus: Corpus) -> None:
    """`WordSigns` builds single- and multi-row signs bounded within the stem block, preserves already-drawn signs, and refuses a stem-less face with `Reason.ABSENT`."""
    rect = ((50, 0, 250, 400),)
    codes = (0x0627, 0x0631, 0x0633, 0x0635, 0x0639, 0x0641, 0x0644, 0x0645, 0x0647, 0x0648, 0x0649, 0x064A, 0x0670, 0xFDF2)
    glyphs = {**dict.fromkeys((f"uni{code:04X}" for code in codes), (300, rect)), "uni0627": (300, ((100, 0, 200, 700),)), "uniFDF2": (300, ((0, 0, 120, 120),)), "space": (200, ())}
    cmap = {code: f"uni{code:04X}" for code in codes} | {0x0020: "space"}
    data = font(glyphs, cmap)
    before = settled(imported(data, NASKH, frozendict()))
    rule = next(item for item in planned(NASKH) if isinstance(item, WordSigns))
    after = settled(rule.applied(before, original=Binary(data=data), corpus=corpus, joinings=frozendict()))

    assert "uni060B" in after.named
    assert "uniFDFA" in after.named
    multi = _box(after, "uniFDFA")
    assert multi[2] - multi[0] <= 1052.0
    assert multi[3] - multi[1] <= 1122.0
    assert after.bounds("uniFDF2") == before.bounds("uniFDF2")

    no_stem = font({"uni0628": (500, rect)}, {0x0628: "uni0628"})
    refused(rule.applied(settled(imported(no_stem, NASKH, frozendict())), original=Binary(data=no_stem), corpus=corpus, joinings=frozendict()), Reason.ABSENT)


# --- [JOINS_SCALE_AND_ORNAMENTS]


def test_joins_aligns_band_to_baseline_bridges_edges_draws_kashida_and_refuses_no_medials(font: functools.partial[bytes], corpus: Corpus) -> None:
    """`Joins` shifts the medial join band onto `y=0`, extends left/right joining edges by `ceil(overlap * upm)`, draws kashida as the band rectangle, and refuses faces lacking medial forms."""
    glyphs = {
        "uni0628": (500, ((50, 80, 450, 200),)),
        "uni0628.init": (500, ((20, 80, 450, 200),)),
        "uni0628.medi": (500, ((0, 80, 500, 200),)),
        "uni0628.fina": (500, ((50, 80, 480, 200),)),
        "uni0640": (300, ((0, 80, 300, 200),)),
    }
    features = "feature init { sub uni0628 by uni0628.init; } init;\nfeature medi { sub uni0628 by uni0628.medi; } medi;\nfeature fina { sub uni0628 by uni0628.fina; } fina;"
    joinings = frozendict({0x0628: (Joining.DUAL, "BEH"), 0x0640: (Joining.CAUSING, "No_Joining_Group")})
    data = font(glyphs, {0x0628: "uni0628", 0x0640: "uni0640"}, features)
    rule = Joins(overlap=0.02, kashida=0x0640)
    after = settled(rule.applied(settled(imported(data, NASKH, joinings)), original=Binary(data=data), corpus=corpus, joinings=joinings))

    medi_box, init_box, fina_box, kashida_box = (_box(after, name) for name in ("uni0628.medi", "uni0628.init", "uni0628.fina", "uni0640"))
    assert medi_box == (-20.0, 0.0, 520.0, 120.0)
    assert init_box[0] == pytest.approx(-20.0)
    assert fina_box[2] == pytest.approx(520.0)
    assert kashida_box == (-20.0, 0.0, 270.0, 120.0)
    assert after.named["uni0640"].advance == pytest.approx(250.0)

    no_medi = font({"uni0628": glyphs["uni0628"]}, {0x0628: "uni0628"})
    refused(rule.applied(settled(imported(no_medi, NASKH, joinings)), original=Binary(data=no_medi), corpus=corpus, joinings=joinings), Reason.ABSENT)


def test_scale_scales_script_and_non_script_separately_caps_marked_span_and_refuses_missing_stem(font: functools.partial[bytes], corpus: Corpus) -> None:
    """`Scale` targets `height` on script glyphs (capped by `corpus.marked`), moves non-script glyphs by `upm / source.upm` alone, rounds metrics to 2048 UPM, and refuses missing stems."""
    glyphs = {"uni0627": (300, ((100, 0, 200, 500),)), "A": (500, ((50, 0, 450, 600),)), "uni064E": (0, ((-50, 1200, 50, 1500),))}
    data = font(glyphs, {0x0627: "uni0627", 0x0041: "A", 0x064E: "uni064E"})
    source = settled(imported(data, NASKH, frozendict()))
    rule = Scale(script=NASKH.genre.script, height=0.70, cap=1.50)

    uncapped = settled(rule.applied(source, original=Binary(data=data), corpus=corpus))
    assert uncapped.upm == 2048
    alef_box, latin_box = _box(uncapped, "uni0627"), _box(uncapped, "A")
    assert alef_box[3] == pytest.approx(1433.6, abs=2.0)
    assert latin_box[3] == pytest.approx(1228.8, abs=2.0)

    capped = settled(rule.applied(source, original=Binary(data=data), corpus=msgspec.structs.replace(corpus, marked=("\u0627\u064e",))))
    assert _box(capped, "uni0627")[3] < alef_box[3]

    unscaled = settled(Scale(script=NASKH.genre.script, height=None, cap=1.50).applied(source, original=Binary(data=data), corpus=corpus))
    assert _box(unscaled, "uni0627")[3] == pytest.approx(1024.0, abs=2.0)

    no_stem = font({"A": glyphs["A"]}, {0x0041: "A"})
    refused(rule.applied(settled(imported(no_stem, NASKH, frozendict())), original=Binary(data=no_stem), corpus=corpus), Reason.ABSENT)


def test_ornaments_deduplicates_shapes_keeps_tiles_drops_text_and_adds_nbsp(font: functools.partial[bytes], rebuilt: functools.partial[Source]) -> None:
    """`Ornaments` drops text-encoded glyphs, merges near-identical shapes retaining existing PUA codes, centers non-tiles, preserves overlapping tiles' advance, and sets space + NBSP."""
    glyphs = {
        "space": (300, ()),
        "A": (500, ((50, 0, 450, 600),)),
        "dup_unencoded": (400, ((0, 0, 200, 200),)),
        "dup_pua": (400, ((50, 50, 250, 250),)),
        "distinct_bar": (400, ((20, 0, 320, 100),)),
        "tile": (400, ((-20, 0, 420, 400),)),
    }
    cmap = {0x0020: "space", 0x0041: "A", 0xE050: "dup_pua"}
    face = OrnamentFace(family="Flora", style="Regular", first=0xE100)
    after = rebuilt(face, font(glyphs, cmap), Ornaments)

    assert 0x0041 not in after.encoded
    assert after.encoded[0x0020] == "space"
    assert after.encoded[0x00A0] == "space"
    assert after.named["space"].advance == pytest.approx(0.217 * 1000)

    ornaments = after.by_role(Ornament)
    assert len(ornaments) == 3
    assert {0xE050, 0xE100, 0xE101} == {code for glyph in ornaments for code in glyph.codes}
    tile = next(glyph for glyph in ornaments if (box := after.bounds(glyph.name.text)) is not None and box[0] < 0)
    assert tile.advance == 400.0
    assert after.bounds(tile.name.text) == (-20.0, 0.0, 420.0, 400.0)
    assert isinstance(after.named["space"].role, Space)
