"""`rasm.fonts.sources.outlines`: what a build and its checks measure and redraw on the curves of a real Naskh, each round on outlines with nothing measured yet."""

from functools import reduce
from itertools import chain, pairwise, starmap
import math

import msgspec
import pytest
lazy from fontTools.pens.boundsPen import BoundsPen

from rasm.fonts.faces import Proportions
from rasm.fonts.opentype import OpenTypeFont
from rasm.fonts.scripts.languages import Coverage, Script
from rasm.fonts.sources.outlines import Box, Outline
from rasm.testing.bench import BenchmarkFixture, counted, digest_bytes, traced

# --- [OPERATIONS] -----------------------------------------------------------------------


def _fresh(outlines: tuple[Outline, ...], /) -> tuple[Outline, ...]:
    return tuple(Outline(outline.contours) for outline in outlines)


def _digest(values: tuple[float, ...], /) -> str:
    return digest_bytes(msgspec.json.encode(tuple(round(value, 1) for value in values)))


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="module")
def texts() -> tuple[tuple[str, str], ...]:
    """Every line of the Persian and Arabic texts with the language it is written in."""
    return tuple((text, language.tag) for language in Coverage().languages for text in language.corpus.lines)


@pytest.fixture(scope="module")
def lines(naskh: OpenTypeFont, texts: tuple[tuple[str, str], ...]) -> tuple[tuple[Outline, ...], ...]:
    """Drawings along each line."""
    return tuple(tuple(filter(None, naskh.outlines(naskh.shaped(text, language=language)))) for text, language in texts)


# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_line_outlined(benchmark: BenchmarkFixture, naskh: OpenTypeFont, texts: tuple[tuple[str, str], ...]) -> None:
    """Shapes every line through one open font and places the drawing of each glyph, its left edge where fontTools draws it."""
    shapes = naskh.tables.getGlyphSet()

    def run() -> tuple[tuple[Outline, ...], ...]:
        return tuple(naskh.outlines(naskh.shaped(text, language=language)) for text, language in texts)

    def edge(name: str, /) -> float:
        pen = BoundsPen(shapes)
        shapes[name].draw(pen)
        return float(pen.bounds[0]) if pen.bounds else math.inf

    edges = {name: edge(name) for name in naskh.order}
    placed = tuple(outline.bounds.xmin if outline.bounds else math.inf for outlines in benchmark(run) for outline in outlines)
    assert placed == pytest.approx(tuple(edges[glyph.name] + glyph.x for text, language in texts for glyph in naskh.shaped(text, language=language).glyphs), abs=0.5)
    benchmark.extra_info |= {"digest": _digest(tuple(filter(math.isfinite, placed))), **counted(run, calls=2)}


def test_outline_union(benchmark: BenchmarkFixture, lines: tuple[tuple[Outline, ...], ...]) -> None:
    """Unites the glyphs of each line, joins and marks overlapping, over the joint extent of its glyphs."""

    def run() -> tuple[Outline, ...]:
        return tuple(Outline.union(*_fresh(line)) for line in lines)

    edges = tuple(edge for outline in benchmark(run) if (box := outline.bounds) is not None for edge in msgspec.structs.astuple(box))
    extents = (reduce(Box.__or__, (box for outline in line if (box := outline.bounds) is not None)) for line in lines)
    assert edges == pytest.approx(tuple(chain.from_iterable(map(msgspec.structs.astuple, extents))), abs=0.5)
    benchmark.extra_info |= {"digest": _digest(edges), **counted(run, calls=2), **traced(run)}


def test_outline_groups(benchmark: BenchmarkFixture, naskh: OpenTypeFont) -> None:
    """Splits every glyph of the font into its fills, dots and hamzas apart from the body, which fill the glyph's area together."""
    glyphs = tuple(outline for name in naskh.order if (outline := naskh.outline(name)).area > 0)

    def run() -> tuple[tuple[Outline, ...], ...]:
        return tuple(outline.groups for outline in _fresh(glyphs))

    grouped = benchmark(run)
    assert tuple(math.fsum(group.area for group in groups) for groups in grouped) == pytest.approx(tuple(outline.area for outline in glyphs), rel=1e-4)
    benchmark.extra_info |= {"digest": _digest(tuple(map(len, grouped))), **counted(run, calls=2), **traced(run)}


def test_outline_gap(benchmark: BenchmarkFixture, lines: tuple[tuple[Outline, ...], ...]) -> None:
    """Measures the gap between neighbors on each line, no less than their extents leave and no deeper than half of what these share."""
    pairs = tuple(chain.from_iterable(map(pairwise, lines)))

    def run() -> tuple[float, ...]:
        return tuple(starmap(Outline.gap, map(_fresh, pairs)))

    def least(one: Box, other: Box, /) -> float:
        across, up = max(other.xmin - one.xmax, one.xmin - other.xmax), max(other.ymin - one.ymax, one.ymin - other.ymax)
        return max(across, up) / 2 if max(across, up) < 0 else math.hypot(max(across, 0.0), max(up, 0.0)) - 0.25

    gaps = benchmark(run)
    boxes = ((one.bounds, other.bounds) for one, other in pairs)
    assert all(math.isfinite(gap) and (one is None or other is None or gap >= least(one, other)) for gap, (one, other) in zip(gaps, boxes, strict=True))
    benchmark.extra_info |= {"digest": _digest(gaps), **counted(run, calls=2), **traced(run)}


def test_outline_restroked(benchmark: BenchmarkFixture, naskh: OpenTypeFont) -> None:
    """Redraws each vowel mark to the pen a text face gives it, each no farther from the pen than it was drawn or within a twentieth of it."""
    script = Script()
    pen = Proportions().mark_weights[0] * naskh.outline(naskh.encoded[script.stem]).stroke
    marks = tuple(filter(None, (naskh.outline(naskh.encoded[code]) for code in sorted(script.marks.keys() & naskh.encoded.keys()))))

    def run() -> tuple[Outline, ...]:
        return tuple(mark.restroked(pen) for mark in _fresh(marks))

    strokes = tuple(mark.stroke for mark in benchmark(run))
    assert all(abs(stroke - pen) <= max(abs(mark.stroke - pen), 0.05 * pen) for stroke, mark in zip(strokes, marks, strict=True))
    benchmark.extra_info |= {"digest": _digest(strokes), **counted(run, calls=2), **traced(run)}
