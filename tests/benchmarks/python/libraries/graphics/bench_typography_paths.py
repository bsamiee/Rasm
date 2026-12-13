"""`rasm.typography.outlines.paths`: unions of the glyphs of shaped words and lines, fill groups of every glyph a declared Text Naskh original draws, and stroke offsets of those glyphs."""

from collections.abc import Callable
from functools import reduce
from itertools import groupby
import math

import msgspec
import pytest

from rasm.testing.bench import BenchmarkFixture, counted, digest_bytes, fixture_cache_filter, traced
from rasm.typography.faces.glyphs import Point
from rasm.typography.outlines.paths import area, bounds, Box, groups, offset, union
from rasm.typography.shaping.corpus import Corpus
from rasm.typography.shaping.runs import Binary

# --- [CONSTANTS] ------------------------------------------------------------------------

_SPANS = (
    pytest.param(lambda placed: tuple(tuple(group) for filled, group in groupby(placed, key=bool) if filled), id="span=word"),
    pytest.param(lambda placed: (tuple(filter(None, placed)),), id="span=line"),
)
_DISTANCES = (pytest.param(-12.0, id="distance=-12"), pytest.param(12.0, id="distance=12"))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _flat(boxes: tuple[Box | None, ...], /) -> tuple[float | None, ...]:
    """Returns the edges of each extent in field order, one `None` for an empty one."""
    return tuple(edge for box in boxes for edge in (msgspec.structs.astuple(box) if box is not None else (None,)))


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(scope="module")
def glyphs(naskh: tuple[bytes, Corpus]) -> tuple[tuple[tuple[Point, ...], ...], ...]:
    """Returns the outline of every glyph of the declared original that fills any area, drawn outside the budgets and rounds that read it."""
    binary = Binary(data=naskh[0])
    return tuple(outline for name in binary.order if (outline := binary.outline(name)) and area(outline) > 0)


# --- [BENCHMARKS] -----------------------------------------------------------------------

# --- [TIMING]


@pytest.mark.parametrize("split", _SPANS)
def test_outline_union(
    benchmark: BenchmarkFixture,
    naskh: tuple[bytes, Corpus],
    split: Callable[[tuple[tuple[tuple[Point, ...], ...], ...]], tuple[tuple[tuple[tuple[Point, ...], ...], ...], ...]],
) -> None:
    """Unites the placed glyphs of each word or whole line of shaped corpus runs, joins and marks overlapping, each union spanning its glyphs' joint extent."""
    data, corpus = naskh
    binary = Binary(data=data)
    spans = tuple(span for line in corpus.lines for span in split(binary.drawn(binary.shaped(line, language="fa"))))

    def run() -> tuple[tuple[tuple[Point, ...], ...], ...]:
        return tuple(union(*span) for span in spans)

    edges = _flat(tuple(map(bounds, benchmark(run))))
    assert edges == pytest.approx(_flat(tuple(reduce(Box.__or__, filter(None, map(bounds, span))) for span in spans)), abs=0.5)
    benchmark.extra_info |= {"digest": digest_bytes(msgspec.json.encode(edges)), **counted(run, calls=4), **traced(run)}


def test_outline_groups(benchmark: BenchmarkFixture, glyphs: tuple[tuple[tuple[Point, ...], ...], ...]) -> None:
    """Splits every glyph the face draws into fill groups, each dot and hamza apart from its body and each ring holding its core, the groups together filling the glyph's area."""

    def run() -> tuple[tuple[tuple[tuple[Point, ...], ...], ...], ...]:
        return tuple(map(groups, glyphs))

    grouped = benchmark(run)
    assert tuple(math.fsum(map(area, parts)) for parts in grouped) == pytest.approx(tuple(map(area, glyphs)), rel=1e-4)
    benchmark.extra_info |= {"digest": digest_bytes(msgspec.json.encode(tuple(len(parts) for parts in grouped))), **counted(run, calls=2), **traced(run)}


@pytest.mark.parametrize("distance", _DISTANCES)
def test_outline_offset(benchmark: BenchmarkFixture, glyphs: tuple[tuple[tuple[Point, ...], ...], ...], distance: float) -> None:
    """Grows or shrinks every glyph the face draws by a stroke distance, each filled area moving the way the distance points."""

    def run() -> tuple[tuple[tuple[Point, ...], ...], ...]:
        return tuple(offset(glyph, distance) for glyph in glyphs)

    areas = tuple(map(area, benchmark(run)))
    assert all((moved - area(glyph)) * distance > 0 for moved, glyph in zip(areas, glyphs, strict=True))
    benchmark.extra_info |= {"digest": digest_bytes(msgspec.json.encode(tuple(round(moved, 1) for moved in areas))), **counted(run, calls=2)}


# --- [MEMORY]


@pytest.mark.parametrize(
    "repeats",
    [
        pytest.param(20, id="peak", marks=pytest.mark.limit_memory("8 MB")),
        pytest.param(20, id="leaks", marks=pytest.mark.limit_leaks("0 B", filter_fn=fixture_cache_filter())),
        pytest.param(20, id="objects", marks=pytest.mark.limit_leaked_objects()),
    ],
)
def test_outline_groups_memory(glyphs: tuple[tuple[tuple[Point, ...], ...], ...], repeats: int) -> None:
    """Splits the face's first 64 drawn glyphs into fill groups repeatedly, every pass equal to the first and no native path or contour kept."""
    expected = tuple(map(groups, glyphs[:64]))
    assert all(tuple(map(groups, glyphs[:64])) == expected for _ in range(repeats))
