"""`rasm.typography.outlines.paths`: unions of the glyphs of shaped words and lines, fill groups of every glyph a declared Text Naskh original draws, and stroke offsets of those glyphs."""

from bisect import bisect_right
from collections.abc import Callable
from functools import reduce
from itertools import groupby, starmap
import math
import re

import msgspec
import pytest

from rasm.testing.bench import BenchmarkFixture, counted, digest_bytes, traced
from rasm.typography.faces.glyphs import Point
from rasm.typography.outlines.paths import area, bounds, Box, groups, offset, union
from rasm.typography.shaping.runs import Binary, Shaped

# --- [OPERATIONS] -----------------------------------------------------------------------


def _words(shaped: Shaped, outlines: tuple[tuple[tuple[Point, ...], ...], ...], /) -> tuple[tuple[tuple[tuple[Point, ...], ...], ...], ...]:
    """Groups drawn outlines by source words using HarfBuzz's UTF-8 byte clusters."""
    ends = tuple(space.end() for space in re.finditer(rb"\s+", shaped.text.encode()))
    drawn = ((placed.cluster, outline) for placed, outline in zip(shaped.placed, outlines, strict=True) if outline)
    return tuple(tuple(outline for _, outline in word) for _, word in groupby(drawn, key=lambda row: bisect_right(ends, row[0])))


def _flat(boxes: tuple[Box | None, ...], /) -> tuple[float | None, ...]:
    """Returns the edges of each extent in field order, one `None` for an empty one."""
    return tuple(edge for box in boxes for edge in (msgspec.structs.astuple(box) if box is not None else (None,)))


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(scope="module")
def glyphs(naskh: Binary) -> tuple[tuple[tuple[Point, ...], ...], ...]:
    """Returns the outline of every glyph of the declared original that fills any area, drawn outside the rounds that read it."""
    return tuple(outline for name in naskh.order if (outline := naskh.outline(name)) and area(outline) > 0)


# --- [BENCHMARKS] -----------------------------------------------------------------------

# --- [TIMING]


@pytest.mark.parametrize("split", [pytest.param(_words, id="span=word"), pytest.param(lambda _, outlines: (tuple(filter(None, outlines)),), id="span=line")])
def test_outline_union(
    benchmark: BenchmarkFixture,
    naskh: Binary,
    naskh_runs: tuple[Shaped, ...],
    split: Callable[[Shaped, tuple[tuple[tuple[Point, ...], ...], ...]], tuple[tuple[tuple[tuple[Point, ...], ...], ...], ...]],
) -> None:
    """Unites the placed glyphs of each word or whole line of shaped corpus runs, joins and marks overlapping, each union spanning its glyphs' joint extent."""
    spans = tuple(*split(shaped, naskh.drawn(shaped)) for shaped in naskh_runs)

    def run() -> tuple[tuple[tuple[Point, ...], ...], ...]:
        return tuple(starmap(union, spans))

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


@pytest.mark.parametrize("distance", [pytest.param(-12.0, id="distance=-12"), pytest.param(12.0, id="distance=12")])
def test_outline_offset(benchmark: BenchmarkFixture, glyphs: tuple[tuple[tuple[Point, ...], ...], ...], distance: float) -> None:
    """Grows or shrinks every glyph the face draws by a stroke distance, each filled area moving the way the distance points."""

    def run() -> tuple[tuple[tuple[Point, ...], ...], ...]:
        return tuple(offset(glyph, distance) for glyph in glyphs)

    areas = tuple(map(area, benchmark(run)))
    assert all((moved - area(glyph)) * distance > 0 for moved, glyph in zip(areas, glyphs, strict=True))
    benchmark.extra_info |= {"digest": digest_bytes(msgspec.json.encode(tuple(round(moved, 1) for moved in areas))), **counted(run, calls=2)}
