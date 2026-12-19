"""`rasm.typography.outlines.measure`: signed gaps between glyphs shaping places, a mark against its base and a letter against its neighbour, and recipe marks restroked to a mark pen, over a declared Text Naskh original."""

from collections.abc import Callable
from itertools import groupby, pairwise, product, starmap
import math

import msgspec
import pytest

from rasm.testing.bench import BenchmarkFixture, counted, digest_bytes, traced
from rasm.typography.faces.declaration import Face
from rasm.typography.faces.glyphs import Point
from rasm.typography.outlines.measure import gap, restroked, stroke
from rasm.typography.outlines.paths import bounds, Box
from rasm.typography.shaping.runs import Binary, Placed, Shaped

# --- [TYPES] ----------------------------------------------------------------------------


type _Outline = tuple[tuple[Point, ...], ...]

# --- [OPERATIONS] -----------------------------------------------------------------------


def _attached(rows: tuple[tuple[Placed, _Outline], ...], marks: frozenset[str], /) -> tuple[tuple[_Outline, _Outline], ...]:
    """Pairs each drawn mark with the drawn base HarfBuzz merged into its cluster, the pairs anchors and mark clearance measure."""
    clusters = (tuple((placed.glyph in marks, outline) for placed, outline in group if outline) for _, group in groupby(rows, key=lambda row: row[0].cluster))
    return tuple(*product((outline for mark, outline in cluster if not mark), (outline for mark, outline in cluster if mark)) for cluster in clusters)


def _adjacent(rows: tuple[tuple[Placed, _Outline], ...], marks: frozenset[str], /) -> tuple[tuple[_Outline, _Outline], ...]:
    """Pairs each two neighbouring drawn letters in visual order, joined ones overlapping, the pairs spacing and part clearance measure."""
    return tuple(pairwise(outline for placed, outline in rows if outline and placed.glyph not in marks))


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("select", [pytest.param(_attached, id="pair=mark"), pytest.param(_adjacent, id="pair=letter")])
def test_outline_gap(
    benchmark: BenchmarkFixture, naskh: Binary, naskh_runs: tuple[Shaped, ...], select: Callable[[tuple[tuple[Placed, _Outline], ...], frozenset[str]], tuple[tuple[_Outline, _Outline], ...]]
) -> None:
    """Disjoint glyphs respect their boxes' separation. An overlap's inscribed circle must fit inside the intersection of their boxes."""
    pairs = tuple(*select(tuple(zip(shaped.placed, naskh.drawn(shaped), strict=True)), naskh.marks) for shaped in naskh_runs)

    def run() -> tuple[float, ...]:
        return tuple(starmap(gap, pairs))

    def lower_bound(a: _Outline, b: _Outline, /) -> float:
        match bounds(a), bounds(b):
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


def test_outline_restroked(benchmark: BenchmarkFixture, face: Face, naskh: Binary) -> None:
    """Restrokes each recipe mark the original draws to the mark pen the genre's lower band gives its stem stroke, as the mark rule does, each fit no farther from the pen than its mark was or within a twentieth of it."""
    script = face.genre.script
    pen = face.genre.mark[0] * stroke(naskh.outline(naskh.encoded[script.stem]))
    marks = tuple(filter(None, map(naskh.outline, (naskh.encoded[code] for code in sorted(script.recipes.keys() & naskh.encoded.keys())))))

    def run() -> tuple[_Outline, ...]:
        return tuple(restroked(mark, pen) for mark in marks)

    strokes = tuple(map(stroke, benchmark(run)))
    assert all(abs(fit - pen) <= max(abs(stroke(mark) - pen), 0.05 * pen) for fit, mark in zip(strokes, marks, strict=True))
    benchmark.extra_info |= {"digest": digest_bytes(msgspec.json.encode(tuple(round(fit, 2) for fit in strokes))), **counted(run, calls=2), **traced(run)}
