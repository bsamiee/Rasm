"""Benchmarks for `rasm_typography` HarfBuzz shaping (`Binary.shaped`) and glyph contour extraction."""

import math

import msgspec
import pytest
from rasm_typography import Binary

from conftest import BenchmarkFixture
from fixtures.records import digest_bytes
from fixtures.typography import build_probe_font, shaping_texts

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("run_count,rtl_marked", [pytest.param(20, False, id="easy-20-plain"), pytest.param(400, True, id="hard-400-marked-rtl")])
def test_bench_typography_shaping_runs(benchmark: BenchmarkFixture, run_count: int, *, rtl_marked: bool) -> None:
    """Measures `Binary.shaped` across short unmarked vs long diacritic-heavy Perso-Arabic runs."""
    data, _, _ = build_probe_font(22, with_features=True)
    binary = Binary(data=data)
    texts = shaping_texts(run_count, rtl_marked=rtl_marked)

    def run() -> tuple[int, float, str]:
        shaped = tuple(binary.shaped(text, language="fa", direction="rtl") for text in texts)
        glyph_total = sum(len(item.placed) for item in shaped)
        width_total = math.fsum(item.width for item in shaped)
        return glyph_total, width_total, digest_bytes("|".join(item.serialized for item in shaped[:8]).encode())

    glyph_total, width_total, digest = benchmark(run)
    assert glyph_total >= run_count
    assert width_total > 0.0
    assert len(digest) == 16


@pytest.mark.parametrize("letter_count,with_features", [pytest.param(6, False, id="easy-6-bare"), pytest.param(22, True, id="hard-22-full-perso-arabic")])
def test_bench_typography_binary_pieces(benchmark: BenchmarkFixture, letter_count: int, *, with_features: bool) -> None:
    """Measures `Binary.pieces` contour extraction across all encoded glyphs of a font binary."""
    data, _, _ = build_probe_font(letter_count, with_features=with_features)
    glyph_names = tuple(name for name in Binary(data=data).order if name not in {".notdef", "space"})

    def run() -> tuple[int, float]:
        binary = Binary(data=data)
        extracted = tuple(binary.pieces(name) for name in glyph_names)
        piece_total = sum(len(group) for group in extracted)
        area_total = math.fsum(part[0] for group in extracted for part in group)
        return piece_total, area_total

    piece_total, area_total = benchmark(run)
    assert piece_total >= len(glyph_names)
    assert area_total > 0.0
    assert len(digest_bytes(msgspec.json.encode((piece_total, round(area_total, 2))))) == 16
