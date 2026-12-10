"""Benchmarks for `rasm_typography` OpenType rule compilation: face import, `Anchors`, `Spacing`, and vertical `Metrics`."""

from io import BytesIO

from fontTools.ttLib import TTFont
import msgspec
import pytest
from rasm_testing import settled
from rasm_typography import Anchors, Binary, imported, Metrics, planned, Spacing

from conftest import BenchmarkFixture
from fixtures.records import digest_bytes
from fixtures.typography import build_probe_font, NASKH_FACE

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("letter_count,with_features", [pytest.param(6, False, id="easy-6-bare"), pytest.param(22, True, id="hard-22-full-perso-arabic")])
def test_bench_typography_rules_anchors_and_spacing(benchmark: BenchmarkFixture, letter_count: int, *, with_features: bool) -> None:
    """Measures `imported` + `Anchors.applied` + `Spacing.applied` across minimal vs full Perso-Arabic probe fonts."""
    data, joinings, corpus = build_probe_font(letter_count, with_features=with_features)
    rules = planned(NASKH_FACE)
    anchors_rule = next(rule for rule in rules if isinstance(rule, Anchors))
    spacing_rule = next(rule for rule in rules if isinstance(rule, Spacing))
    binary = Binary(data=data)

    def run() -> tuple[int, int, int]:
        source = settled(imported(data, NASKH_FACE, joinings))
        anchored = settled(anchors_rule.applied(source, original=binary, corpus=corpus, joinings=joinings))
        spaced = settled(spacing_rule.applied(anchored, original=binary, corpus=corpus, joinings=joinings))
        anchor_total = sum(len(glyph.anchors) for glyph in spaced.glyphs)
        return len(spaced.glyphs), len(spaced.lookups), anchor_total

    glyph_count, lookup_count, anchor_total = benchmark(run)
    assert glyph_count >= letter_count
    assert anchor_total > 0
    assert len(digest_bytes(msgspec.json.encode((glyph_count, lookup_count, anchor_total)))) == 16


@pytest.mark.parametrize("letter_count,with_features", [pytest.param(6, False, id="easy-6-bare"), pytest.param(22, True, id="hard-22-full-perso-arabic")])
def test_bench_typography_metrics_measurement(benchmark: BenchmarkFixture, letter_count: int, *, with_features: bool) -> None:
    """Measures vertical `Metrics.measured` across Easy and Hard Perso-Arabic corpora."""
    data, joinings, corpus = build_probe_font(letter_count, with_features=with_features)
    source = settled(imported(data, NASKH_FACE, joinings))
    metrics_rule = next(rule for rule in planned(NASKH_FACE) if isinstance(rule, Metrics))
    binary = Binary(data=TTFont(BytesIO(data)))

    vertical = benchmark(lambda: metrics_rule.measured(source, corpus=corpus, binary=binary))
    assert vertical.win_ascent > 0
    assert vertical.ascender > vertical.descender
    assert len(digest_bytes(msgspec.json.encode((vertical.ascender, vertical.descender, vertical.win_ascent, vertical.win_descent)))) == 16
