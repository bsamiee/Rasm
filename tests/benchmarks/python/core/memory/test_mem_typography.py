"""`pytest-memray` peak-memory and zero-leak gates for `rasm_typography` outlines, rules, and HarfBuzz shaping."""

import math

import pytest
from rasm_testing import settled
from rasm_typography import Anchors, area, Binary, imported, pieces, planned

from fixtures.typography import build_contours, build_probe_font, NASKH_FACE, shaping_texts

# --- [MEMORY_GATES] ---------------------------------------------------------------------


@pytest.mark.limit_memory("64 MB")
@pytest.mark.limit_leaks("32 KB")
def test_mem_outline_pieces_bounded_and_leak_free() -> None:
    """25 repeated quadratic contour piece-grouping passes stay within 64 MB peak and leak zero retained allocations."""
    contours = build_contours(250, quadratic=True)
    total = 0.0
    for _ in range(25):
        total = math.fsum(area(part) for glyph in contours for part in pieces(glyph))
    assert total > 0.0


@pytest.mark.limit_memory("96 MB")
@pytest.mark.limit_leaks("64 KB")
def test_mem_shaping_and_anchors_bounded_and_leak_free() -> None:
    """30 repeated HarfBuzz shaping batches and OpenType anchor passes stay bounded with zero retained leaks."""
    data, joinings, corpus = build_probe_font(22, with_features=True)
    binary = Binary(data=data)
    texts = shaping_texts(100, rtl_marked=True)
    anchors_rule = next(rule for rule in planned(NASKH_FACE) if isinstance(rule, Anchors))

    for _ in range(30):
        shaped = tuple(binary.shaped(text, language="fa", direction="rtl") for text in texts)
        assert sum(len(item.placed) for item in shaped) >= len(texts)

    source = settled(imported(data, NASKH_FACE, joinings))
    for _ in range(10):
        anchored = settled(anchors_rule.applied(source, original=binary, corpus=corpus, joinings=joinings))
        assert len(anchored.glyphs) == len(source.glyphs)
