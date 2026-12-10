"""Benchmarks for `rasm_typography` outline geometry: piece grouping, area/perimeter, broad-nib sweeping, extrusion, and monoline strokes."""

import math

import msgspec
import pytest

from rasm.testing.bench import BenchmarkFixture, digest_bytes, fixture_cache_filter, memory_footprint, memory_footprint_budget
from rasm_typography import area, extruded, monoline, perimeter, pieces, Point, swept

# --- [OPERATIONS] -----------------------------------------------------------------------


def _rect_points(xmin: float, ymin: float, xmax: float, ymax: float, *, cw: bool = False) -> tuple[Point, ...]:
    ccw = (Point(x=xmin, y=ymin), Point(x=xmax, y=ymin), Point(x=xmax, y=ymax), Point(x=xmin, y=ymax))
    return ccw[::-1] if cw else ccw


def _arch_contour(index: int, *, quadratic: bool) -> tuple[Point, ...]:
    phase = (index % 17) * 14.0
    width = 240.0 + (index % 7) * 35.0
    height = 180.0 + (index % 5) * 45.0
    if not quadratic:
        return _rect_points(phase, 0.0, phase + width, height)
    return (
        Point(x=phase, y=0.0, on=True),
        Point(x=phase + width * 0.15, y=-height * 0.35, on=False),
        Point(x=phase + width * 0.85, y=-height * 0.35, on=False),
        Point(x=phase + width, y=0.0, on=True),
        Point(x=phase + width * 0.5, y=height * 1.4, on=False),
    )


def _contours(count: int, *, quadratic: bool) -> tuple[tuple[tuple[Point, ...], ...], ...]:
    """Generates `count` deterministic glyph contour tuples (outer + optional hole/island) for outline benchmarks."""
    return tuple(
        (
            _arch_contour(index, quadratic=quadratic),
            _rect_points(center - 40, 20, center + 40, 60, cw=True),
            *((_rect_points(center - 20, 30, center + 20, 45),) if quadratic and index % 3 == 0 else ()),
        )
        for index in range(count)
        for center in (((index % 17) * 14 + (240 + (index % 7) * 35) / 2),)
    )


def _skeletons(count: int, *, quadratic: bool) -> tuple[tuple[tuple[Point, ...], ...], ...]:
    """Generates `count` open calligraphic stroke skeletons for `swept`, `extruded`, and `monoline` benchmarks."""
    return tuple(
        (
            (
                Point(x=0.0, y=0.0, on=True),
                Point(x=140.0 + (index % 9) * 18.0, y=260.0 * math.sin((index + 1) * 0.37) + 120.0, on=False),
                Point(x=320.0 + (index % 5) * 24.0, y=20.0 * math.cos(index * 0.5), on=True),
            ),
        )
        if quadratic
        else ((Point(x=0.0, y=0.0), Point(x=240.0 + (index % 7) * 20.0, y=90.0 + (index % 5) * 15.0)),)
        for index in range(count)
    )


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("count,quadratic", [pytest.param(100, False, id="easy-100-linear"), pytest.param(5000, True, id="hard-5000-quadratic")])
def test_bench_outline_pieces_area_and_perimeter(benchmark: BenchmarkFixture, count: int, *, quadratic: bool) -> None:
    """Measures nested contour `pieces` pairing, `area`, and `perimeter` across linear and quadratic multi-ring glyphs."""
    contours = _contours(count, quadratic=quadratic)

    def run() -> tuple[int, float, float]:
        grouped = tuple(part for glyph in contours for part in pieces(glyph))
        return len(grouped), math.fsum(map(area, grouped)), math.fsum(map(perimeter, grouped))

    piece_count, total_area, total_perimeter = benchmark(run)
    assert piece_count == count + ((count + 2) // 3 if quadratic else 0)
    assert math.isfinite(total_area)
    assert total_area > 0.0
    assert math.isfinite(total_perimeter)
    assert total_perimeter > 0.0
    if not quadratic:
        expected_area = math.fsum((240 + (index % 7) * 35) * (180 + (index % 5) * 45) - 80 * 40 for index in range(count))
        expected_perimeter = math.fsum(2 * (240 + (index % 7) * 35 + 180 + (index % 5) * 45 + 80 + 40) for index in range(count))
        assert total_area == pytest.approx(expected_area)
        assert total_perimeter == pytest.approx(expected_perimeter)
    benchmark.extra_info["digest"] = digest_bytes(msgspec.json.encode((piece_count, round(total_area, 3), round(total_perimeter, 3))))


@pytest.mark.parametrize("count,quadratic", [pytest.param(100, False, id="easy-100-straight"), pytest.param(5000, True, id="hard-5000-quadratic-arch")])
def test_bench_outline_nib_sweep_extrude_and_monoline(benchmark: BenchmarkFixture, count: int, *, quadratic: bool) -> None:
    """Measures calligraphic broad-nib `swept`, shadow `extruded`, and `monoline` stroke expansion."""
    skeletons = _skeletons(count, quadratic=quadratic)

    def run() -> tuple[float, float, float]:
        swept_area = math.fsum(area(swept(stroke, 36.0, 28.0)) for stroke in skeletons)
        mono_area = math.fsum(area(monoline(stroke, 22.0)) for stroke in skeletons)
        shadow_area = math.fsum(area(extruded(swept(stroke, 28.0, 15.0), (18.0, -14.0))) for stroke in skeletons)
        return swept_area, mono_area, shadow_area

    swept_area, mono_area, shadow_area = benchmark(run)
    assert swept_area > 0.0
    assert mono_area > 0.0
    assert shadow_area > 0.0
    assert all(math.isfinite(value) for value in (swept_area, mono_area, shadow_area))
    if not quadratic:
        displacements = tuple((last.x - first.x, last.y - first.y) for ((first, last),) in skeletons)
        nib_angle = math.radians(28)
        expected_sweep = math.fsum(36 * abs(dx * math.sin(nib_angle) - dy * math.cos(nib_angle)) for dx, dy in displacements)
        expected_mono = math.fsum(22 * math.hypot(dx, dy) + math.pi * 11**2 for dx, dy in displacements)
        assert swept_area == pytest.approx(expected_sweep, rel=0.02)
        assert mono_area == pytest.approx(expected_mono, rel=0.02)
    benchmark.extra_info["digest"] = digest_bytes(msgspec.json.encode((round(swept_area, 2), round(mono_area, 2), round(shadow_area, 2))))


# --- [MEMORY_GATES] ---------------------------------------------------------------------


@pytest.fixture
def contour_batch() -> tuple[tuple[tuple[Point, ...], ...], ...]:
    """Warms outline machinery before the native-memory trace begins."""
    memory_footprint()
    contours = _contours(250, quadratic=True)
    for glyph in contours:
        pieces(glyph)
    return contours


@pytest.mark.parametrize(
    "budget",
    [
        pytest.param(4 * 1024**2, id="peak", marks=pytest.mark.limit_memory("4 MB")),
        pytest.param(4 * 1024**2, id="leaks", marks=pytest.mark.limit_leaks("0 B", filter_fn=fixture_cache_filter(memory_footprint))),
    ],
)
def test_mem_outline_pieces_bounded_and_leak_free(contour_batch: tuple[tuple[tuple[Point, ...], ...], ...], budget: int) -> None:
    """50 repeated quadratic outline passes release transient grouping allocations."""
    with memory_footprint_budget(budget):
        for _ in range(50):
            measured = math.fsum(area(part) for glyph in contour_batch for part in pieces(glyph))
            assert math.isfinite(measured)
            assert measured > 0
