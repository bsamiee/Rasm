"""`rasm.fonts.sources.outlines`: unions, fill groups, offsets, gaps and restroked marks over the glyphs and shaped lines of a Text Naskh original, every round on outlines whose measures are uncached."""

from bisect import bisect_right
from collections.abc import Callable
from functools import reduce
from itertools import groupby, pairwise, product, starmap
import math
import re

import msgspec
import pytest

from rasm.fonts.faces import Proportions
from rasm.fonts.opentype import GlyphRun, OpenTypeFont, PositionedGlyph
from rasm.fonts.scripts.languages import Script
from rasm.fonts.sources.outlines import Box, Outline
from rasm.testing.bench import BenchmarkFixture, counted, digest_bytes, traced

# --- [OPERATIONS] -----------------------------------------------------------------------


def _fresh(outlines: tuple[Outline, ...], /) -> tuple[Outline, ...]:
    """Returns the same drawings with nothing measured on them yet."""
    return tuple(Outline(outline.contours) for outline in outlines)


def _words(run: GlyphRun, outlines: tuple[Outline, ...], /) -> tuple[tuple[Outline, ...], ...]:
    """Groups drawn outlines by source words using HarfBuzz's UTF-8 byte clusters."""
    ends = tuple(space.end() for space in re.finditer(rb"\s+", run.text.encode()))
    drawn = ((glyph.cluster, outline) for glyph, outline in zip(run.glyphs, outlines, strict=True) if outline)
    return tuple(tuple(outline for _, outline in word) for _, word in groupby(drawn, key=lambda row: bisect_right(ends, row[0])))


def _attached(rows: tuple[tuple[PositionedGlyph, Outline], ...], marks: frozenset[str], /) -> tuple[tuple[Outline, Outline], ...]:
    """Pairs each drawn mark with the drawn base HarfBuzz merged into its cluster, the pairs anchors and mark clearance measure."""
    clusters = (tuple((glyph.name in marks, outline) for glyph, outline in group if outline) for _, group in groupby(rows, key=lambda row: row[0].cluster))
    return tuple(*product((outline for mark, outline in cluster if not mark), (outline for mark, outline in cluster if mark)) for cluster in clusters)


def _adjacent(rows: tuple[tuple[PositionedGlyph, Outline], ...], marks: frozenset[str], /) -> tuple[tuple[Outline, Outline], ...]:
    """Pairs each two neighboring drawn letters in visual order, joined ones overlapping, the pairs spacing and letter clearance measure."""
    return tuple(pairwise(outline for glyph, outline in rows if outline and glyph.name not in marks))


def _flat(boxes: tuple[Box | None, ...], /) -> tuple[float | None, ...]:
    """Returns the edges of each extent in field order, one `None` for an empty one."""
    return tuple(edge for box in boxes for edge in (msgspec.structs.astuple(box) if box is not None else (None,)))


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="module")
def glyphs(naskh: OpenTypeFont) -> tuple[Outline, ...]:
    """Returns the outline of every glyph of the original that fills any area."""
    return tuple(outline for name in naskh.order if (outline := naskh.outline(name)).area > 0)


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("split", [pytest.param(_words, id="span=word"), pytest.param(lambda _, outlines: (tuple(filter(None, outlines)),), id="span=line")])
def test_outline_union(benchmark: BenchmarkFixture, naskh: OpenTypeFont, naskh_runs: tuple[GlyphRun, ...], split: Callable[[GlyphRun, tuple[Outline, ...]], tuple[tuple[Outline, ...], ...]]) -> None:
    """Unites the placed glyphs of each word or whole line of shaped corpus runs, joins and marks overlapping, each union spanning its glyphs' joint extent."""
    spans = tuple(*split(run, naskh.outlines(run)) for run in naskh_runs)

    def run() -> tuple[Outline, ...]:
        return tuple(Outline.union(*_fresh(span)) for span in spans)

    edges = _flat(tuple(outline.bounds for outline in benchmark(run)))
    assert edges == pytest.approx(_flat(tuple(reduce(Box.__or__, filter(None, (outline.bounds for outline in span))) for span in spans)), abs=0.5)
    benchmark.extra_info |= {"digest": digest_bytes(msgspec.json.encode(edges)), **counted(run, calls=4), **traced(run)}


def test_outline_groups(benchmark: BenchmarkFixture, glyphs: tuple[Outline, ...]) -> None:
    """Splits every glyph the face draws into fill groups, each dot and hamza apart from its body and each ring holding its core, the groups together filling the glyph's area."""

    def run() -> tuple[tuple[Outline, ...], ...]:
        return tuple(outline.groups for outline in _fresh(glyphs))

    grouped = benchmark(run)
    assert tuple(math.fsum(group.area for group in groups) for groups in grouped) == pytest.approx(tuple(outline.area for outline in glyphs), rel=1e-4)
    benchmark.extra_info |= {"digest": digest_bytes(msgspec.json.encode(tuple(map(len, grouped)))), **counted(run, calls=2), **traced(run)}


@pytest.mark.parametrize("distance", [pytest.param(-12.0, id="distance=-12"), pytest.param(12.0, id="distance=12")])
def test_outline_offset(benchmark: BenchmarkFixture, glyphs: tuple[Outline, ...], distance: float) -> None:
    """Grows or shrinks every glyph the face draws by a stroke distance, each filled area moving the way the distance points."""

    def run() -> tuple[Outline, ...]:
        return tuple(outline.offset(distance) for outline in _fresh(glyphs))

    areas = tuple(outline.area for outline in benchmark(run))
    assert all((moved - outline.area) * distance > 0 for moved, outline in zip(areas, glyphs, strict=True))
    benchmark.extra_info |= {"digest": digest_bytes(msgspec.json.encode(tuple(round(moved, 1) for moved in areas))), **counted(run, calls=2)}


@pytest.mark.parametrize("select", [pytest.param(_attached, id="pair=mark"), pytest.param(_adjacent, id="pair=letter")])
def test_outline_gap(
    benchmark: BenchmarkFixture,
    naskh: OpenTypeFont,
    naskh_runs: tuple[GlyphRun, ...],
    select: Callable[[tuple[tuple[PositionedGlyph, Outline], ...], frozenset[str]], tuple[tuple[Outline, Outline], ...]],
) -> None:
    """Measures the gaps shaping leaves. Disjoint glyphs respect their boxes' separation, and an overlap's inscribed circle fits inside the intersection of their boxes."""
    pairs = tuple(*select(tuple(zip(run.glyphs, naskh.outlines(run), strict=True)), naskh.marks) for run in naskh_runs)

    def run() -> tuple[float, ...]:
        return tuple(starmap(Outline.gap, map(_fresh, pairs)))

    def lower_bound(a: Outline, b: Outline, /) -> float:
        match a.bounds, b.bounds:
            case (Box() as one, Box() as two) if (shared := one & two) is not None:
                return -min(shared.width, shared.height) / 2
            case Box() as one, Box() as two:
                distance = math.hypot(max(two.xmin - one.xmax, one.xmin - two.xmax, 0.0), max(two.ymin - one.ymax, one.ymin - two.ymax, 0.0))
                return max(0.0, distance - 0.25)
            case _:
                return math.inf

    gaps = benchmark(run)
    assert gaps
    assert all(math.isfinite(value) and value >= lower_bound(a, b) for value, (a, b) in zip(gaps, pairs, strict=True))
    benchmark.extra_info |= {"digest": digest_bytes(msgspec.json.encode(tuple(round(value, 2) for value in gaps))), **counted(run, calls=4), **traced(run)}


def test_outline_restroked(benchmark: BenchmarkFixture, naskh: OpenTypeFont) -> None:
    """Restrokes each vowel mark the original draws to the pen the face's least mark weight gives its stem stroke, as the marks step does, each fit no farther from the pen than its mark was or within a twentieth of it."""
    script, proportions = Script(), Proportions()
    pen = proportions.mark_weights[0] * naskh.outline(naskh.encoded[script.stem]).stroke
    marks = tuple(filter(None, (naskh.outline(naskh.encoded[code]) for code in sorted(script.marks.keys() & naskh.encoded.keys()))))

    def run() -> tuple[Outline, ...]:
        return tuple(mark.restroked(pen) for mark in _fresh(marks))

    strokes = tuple(mark.stroke for mark in benchmark(run))
    assert all(abs(fit - pen) <= max(abs(mark.stroke - pen), 0.05 * pen) for fit, mark in zip(strokes, marks, strict=True))
    benchmark.extra_info |= {"digest": digest_bytes(msgspec.json.encode(tuple(round(fit, 2) for fit in strokes))), **counted(run, calls=2), **traced(run)}
