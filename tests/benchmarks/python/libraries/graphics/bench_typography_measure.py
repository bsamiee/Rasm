"""`rasm.typography.outlines.measure`: signed gaps between glyphs shaping places, a mark against its base and a letter against its neighbour, and recipe marks restroked to a mark pen, over a declared Text Naskh original."""

from collections.abc import Callable
from itertools import pairwise, permutations, starmap
import math

import msgspec
import pytest

from rasm.testing.bench import BenchmarkFixture, counted, digest_bytes, traced
from rasm.typography.faces.declaration import Face
from rasm.typography.faces.glyphs import Point
from rasm.typography.outlines.measure import gap, restroked, stroke
from rasm.typography.outlines.paths import bounds, Box
from rasm.typography.shaping.corpus import Corpus
from rasm.typography.shaping.runs import Binary

# --- [OPERATIONS] -----------------------------------------------------------------------


def _attached(rows: tuple[tuple[str, int, tuple[tuple[Point, ...], ...]], ...], marks: frozenset[str], /) -> tuple[tuple[tuple[tuple[Point, ...], ...], tuple[tuple[Point, ...], ...]], ...]:
    """Pairs each drawn mark with the drawn base HarfBuzz merged into its cluster, the pairs anchors and mark clearance measure."""
    return tuple((base, mark) for (glyph, cluster, base), (other, held, mark) in permutations(rows, 2) if base and mark and other in marks and glyph not in marks and cluster == held)


def _adjacent(rows: tuple[tuple[str, int, tuple[tuple[Point, ...], ...]], ...], marks: frozenset[str], /) -> tuple[tuple[tuple[tuple[Point, ...], ...], tuple[tuple[Point, ...], ...]], ...]:
    """Pairs each two neighbouring drawn letters in visual order, joined ones overlapping, the pairs spacing and part clearance measure."""
    return tuple(pairwise(outline for glyph, _, outline in rows if outline and glyph not in marks))


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("select", [pytest.param(_attached, id="pair=mark"), pytest.param(_adjacent, id="pair=letter")])
def test_outline_gap(
    benchmark: BenchmarkFixture,
    naskh: tuple[bytes, Corpus],
    select: Callable[[tuple[tuple[str, int, tuple[tuple[Point, ...], ...]], ...], frozenset[str]], tuple[tuple[tuple[tuple[Point, ...], ...], tuple[tuple[Point, ...], ...]], ...]],
) -> None:
    """Measures the signed gap of glyph pairs shaping places over the corpus lines, none under its extents' separation past the flattening tolerance and none negative where those extents part."""
    data, corpus = naskh
    binary = Binary(data=data)
    pairs = tuple(
        pair
        for line in corpus.lines
        for shaped in (binary.shaped(line, language="fa"),)
        for pair in select(tuple(zip(shaped.names, (placed.cluster for placed in shaped.placed), binary.drawn(shaped), strict=True)), binary.marks)
    )

    def run() -> tuple[float, ...]:
        return tuple(starmap(gap, pairs))

    def extent_gap(a: tuple[tuple[Point, ...], ...], b: tuple[tuple[Point, ...], ...], /) -> float:
        """Returns the distance between the extents of two outlines, zero where they meet, the least gap the outlines hold."""
        match bounds(a), bounds(b):
            case Box() as one, Box() as two:
                return math.hypot(max(two.xmin - one.xmax, one.xmin - two.xmax, 0.0), max(two.ymin - one.ymax, one.ymin - two.ymax, 0.0))
            case _:
                return math.inf

    gaps = benchmark(run)
    assert gaps
    assert all(value >= (apart := extent_gap(a, b)) - 0.25 and (value >= 0 or apart == 0) for value, (a, b) in zip(gaps, pairs, strict=True))
    benchmark.extra_info |= {"digest": digest_bytes(msgspec.json.encode(tuple(round(value, 2) for value in gaps))), **counted(run, calls=4), **traced(run)}


def test_outline_restroked(benchmark: BenchmarkFixture, face: Face, naskh: tuple[bytes, Corpus]) -> None:
    """Restrokes each recipe mark the original draws to the mark pen the genre's lower band gives its stem stroke, as the mark rule does, each fit no farther from the pen than its mark was or within a twentieth of it."""
    binary, script = Binary(data=naskh[0]), face.genre.script
    pen = face.genre.mark[0] * stroke(binary.outline(binary.encoded[script.stem]))
    marks = tuple(outline for code in sorted(script.recipes) if code in binary.encoded and (outline := binary.outline(binary.encoded[code])))

    def run() -> tuple[tuple[tuple[Point, ...], ...], ...]:
        return tuple(restroked(mark, pen) for mark in marks)

    strokes = tuple(map(stroke, benchmark(run)))
    assert all(abs(fit - pen) <= max(abs(stroke(mark) - pen), 0.05 * pen) for fit, mark in zip(strokes, marks, strict=True))
    benchmark.extra_info |= {"digest": digest_bytes(msgspec.json.encode(tuple(round(fit, 2) for fit in strokes))), **counted(run, calls=2), **traced(run)}
