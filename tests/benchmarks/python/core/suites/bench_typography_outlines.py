"""Benchmarks for `rasm_typography` outline geometry: piece grouping, area/perimeter, broad-nib sweeping, extrusion, and monoline strokes."""

import math

import msgspec
import pytest
from rasm_typography import area, extruded, monoline, perimeter, pieces, swept

from conftest import BenchmarkFixture
from fixtures.records import digest_bytes
from fixtures.typography import build_contours, build_skeletons

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("count,quadratic", [pytest.param(64, False, id="easy-64-linear"), pytest.param(600, True, id="hard-600-quadratic")])
def test_bench_outline_pieces_area_and_perimeter(benchmark: BenchmarkFixture, count: int, *, quadratic: bool) -> None:
    """Measures nested contour `pieces` pairing, `area`, and `perimeter` across linear and quadratic multi-ring glyphs."""
    contours = build_contours(count, quadratic=quadratic)

    def run() -> tuple[int, float, float]:
        piece_count = 0
        total_area = 0.0
        total_perimeter = 0.0
        for glyph in contours:
            grouped = pieces(glyph)
            piece_count += len(grouped)
            total_area += math.fsum(map(area, grouped))
            total_perimeter += math.fsum(map(perimeter, grouped))
        return piece_count, total_area, total_perimeter

    piece_count, total_area, total_perimeter = benchmark(run)
    assert piece_count >= count
    assert total_area > 0.0
    assert total_perimeter > 0.0
    assert len(digest_bytes(msgspec.json.encode((piece_count, round(total_area, 3), round(total_perimeter, 3))))) == 16


@pytest.mark.parametrize("count,quadratic", [pytest.param(32, False, id="easy-32-straight"), pytest.param(300, True, id="hard-300-quadratic-arch")])
def test_bench_outline_nib_sweep_extrude_and_monoline(benchmark: BenchmarkFixture, count: int, *, quadratic: bool) -> None:
    """Measures calligraphic broad-nib `swept`, shadow `extruded`, and `monoline` stroke expansion."""
    skeletons = build_skeletons(count, quadratic=quadratic)

    def run() -> tuple[float, float, float]:
        swept_area = math.fsum(area(swept(stroke, 36.0, 28.0)) for stroke in skeletons)
        mono_area = math.fsum(area(monoline(stroke, 22.0)) for stroke in skeletons)
        shadow_area = math.fsum(area(extruded(swept(stroke, 28.0, 15.0), (18.0, -14.0))) for stroke in skeletons[: max(4, count // 4)])
        return swept_area, mono_area, shadow_area

    swept_area, mono_area, shadow_area = benchmark(run)
    assert swept_area > 0.0
    assert mono_area > 0.0
    assert shadow_area > 0.0
    assert len(digest_bytes(msgspec.json.encode((round(swept_area, 2), round(mono_area, 2), round(shadow_area, 2))))) == 16
