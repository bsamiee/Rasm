"""`rasm.typography.shaping.runs`: HarfBuzz shaping of corpus runs and the placed outlines of shaped runs over a declared Text Naskh original, through a face each call opens cold or one held warm."""

from collections.abc import Callable
from copy import replace
from functools import partial
from itertools import cycle, islice, repeat

import msgspec
import pytest
lazy import uharfbuzz

from rasm.testing.bench import allocated, BenchmarkFixture, counted, digest_bytes, traced
from rasm.typography.faces.glyphs import Point
from rasm.typography.outlines.paths import bounds
from rasm.typography.shaping.corpus import Corpus
from rasm.typography.shaping.runs import Binary, Shaped

# --- [CONSTANTS] ------------------------------------------------------------------------

_RUNS = (pytest.param(1, id="runs=1"), pytest.param(400, id="runs=400"))
_FACES = (pytest.param(lambda data: partial(Binary, data=data), id="face=cold"), pytest.param(lambda data: repeat(Binary(data=data)).__next__, id="face=warm"))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _placements(run: Shaped, /) -> tuple[tuple[str, int, float, int, int], ...]:
    """Returns the glyph, cluster, advance, and mark offsets of each placed glyph, the record an independent shaper reproduces."""
    return tuple((placed.glyph, placed.cluster, placed.advance, placed.dx, placed.dy) for placed in run.placed)


# --- [BENCHMARKS] -----------------------------------------------------------------------

# --- [TIMING]


@pytest.mark.parametrize("opened", _FACES)
@pytest.mark.parametrize("runs", _RUNS)
def test_binary_shaped(benchmark: BenchmarkFixture, naskh: tuple[Binary, Corpus], runs: int, opened: Callable[[bytes], Callable[[], Binary]]) -> None:
    """Shapes corpus lines in Persian, a cold face paying HarfBuzz's face, font, glyph order, and shape plan on every call and a warm one holding them, each run placed as uharfbuzz places it."""
    original, corpus = naskh
    texts, supplied = tuple(islice(cycle(corpus.lines), runs)), opened(original.data)

    def run() -> tuple[Shaped, ...]:
        return tuple(map(partial(supplied().shaped, language="fa"), texts))

    placements = tuple(map(_placements, benchmark(run)))
    font = uharfbuzz.Font(uharfbuzz.Face(original.data))

    def shaped(text: str, /) -> tuple[tuple[str, int, float, int, int], ...]:
        buffer = uharfbuzz.Buffer()
        buffer.add_utf8(text.encode())
        buffer.guess_segment_properties()
        buffer.language = "fa"
        uharfbuzz.shape(font, buffer, shapers=["ot"])
        return tuple(
            (font.glyph_to_string(info.codepoint), info.cluster, position.x_advance, position.x_offset, position.y_offset)
            for info, position in zip(buffer.glyph_infos, buffer.glyph_positions, strict=True)
        )

    assert placements == tuple(map(shaped, texts))
    benchmark.extra_info |= {"digest": digest_bytes(msgspec.json.encode(placements)), **counted(run, calls=8), **traced(run), **allocated(run, calls=1)}


@pytest.mark.parametrize("opened", _FACES)
@pytest.mark.parametrize("runs", _RUNS)
def test_binary_drawn(benchmark: BenchmarkFixture, naskh: tuple[Binary, Corpus], naskh_runs: tuple[Shaped, ...], runs: int, opened: Callable[[bytes], Callable[[], Binary]]) -> None:
    """Moves each outline point to its placed position with a fresh or warm HarfBuzz outline cache."""
    original, _ = naskh
    supplied = opened(original.data)
    shaped = tuple(islice(cycle(naskh_runs), runs))

    def run() -> tuple[tuple[tuple[tuple[Point, ...], ...], ...], ...]:
        return tuple(map(supplied().drawn, shaped))

    outlines = tuple(*run_outlines for run_outlines in benchmark(run))
    assert outlines == tuple(
        tuple(tuple(replace(point, x=point.x + placed.x, y=point.y + placed.y) for point in contour) for contour in original.outline(placed.glyph)) for item in shaped for placed in item.placed
    )
    extents = tuple(map(bounds, outlines))
    benchmark.extra_info |= {"digest": digest_bytes(msgspec.json.encode(extents)), **counted(run, calls=8), **traced(run)}
