"""`rasm.typography.shaping.runs`: HarfBuzz shaping of corpus runs and the placed outlines of shaped runs over a declared Text Naskh original, through a face each call opens cold or one held warm."""

from collections.abc import Callable
from functools import partial
from itertools import cycle, islice, repeat

import msgspec
import pytest
from uharfbuzz import Buffer, Face, Font, shape

from rasm.testing.bench import allocated, BenchmarkFixture, counted, digest_bytes, fixture_cache_filter, traced
from rasm.typography.faces.glyphs import Point
from rasm.typography.outlines.paths import bounds
from rasm.typography.shaping.corpus import Corpus
from rasm.typography.shaping.runs import Binary, Shaped

# --- [CONSTANTS] ------------------------------------------------------------------------

_RUNS = (pytest.param(1, id="runs=1"), pytest.param(400, id="runs=400"))
_FACES = (pytest.param(lambda data: partial(Binary, data=data), id="face=cold"), pytest.param(lambda data: repeat(Binary(data=data)).__next__, id="face=warm"))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _texts(corpus: Corpus, runs: int, /) -> tuple[str, ...]:
    """Returns `runs` corpus lines in order, the lines repeated past their end."""
    return tuple(islice(cycle(corpus.lines), runs))


def _placements(run: Shaped, /) -> tuple[tuple[str, int, float, int, int], ...]:
    """Returns the glyph, cluster, advance, and mark offsets of each placed glyph, the record an independent shaper reproduces."""
    return tuple((placed.glyph, placed.cluster, placed.advance, placed.dx, placed.dy) for placed in run.placed)


def _reference(data: bytes, /) -> Callable[[str], tuple[tuple[str, int, float, int, int], ...]]:
    """Returns Persian shaping through uharfbuzz alone over one font, the oracle of `Binary.shaped`."""
    font = Font(Face(data))

    def shaped(text: str, /) -> tuple[tuple[str, int, float, int, int], ...]:
        buffer = Buffer()
        buffer.add_utf8(text.encode())
        buffer.guess_segment_properties()
        buffer.language = "fa"
        shape(font, buffer, shapers=["ot"])
        return tuple(
            (font.glyph_to_string(info.codepoint), info.cluster, position.x_advance, position.x_offset, position.y_offset)
            for info, position in zip(buffer.glyph_infos, buffer.glyph_positions, strict=True)
        )

    return shaped


# --- [BENCHMARKS] -----------------------------------------------------------------------

# --- [TIMING]


@pytest.mark.parametrize("opened", _FACES)
@pytest.mark.parametrize("runs", _RUNS)
def test_binary_shaped(benchmark: BenchmarkFixture, naskh: tuple[bytes, Corpus], runs: int, opened: Callable[[bytes], Callable[[], Binary]]) -> None:
    """Shapes corpus lines in Persian, a cold face paying HarfBuzz's face, font, glyph order, and shape plan on every call and a warm one holding them, each run placed as uharfbuzz places it."""
    data, corpus = naskh
    texts, supplied = _texts(corpus, runs), opened(data)

    def run() -> tuple[Shaped, ...]:
        return tuple(map(partial(supplied().shaped, language="fa"), texts))

    placements = tuple(map(_placements, benchmark(run)))
    assert placements == tuple(map(_reference(data), texts))
    benchmark.extra_info |= {"digest": digest_bytes(msgspec.json.encode(placements)), **counted(run, calls=8), **traced(run), **allocated(run, calls=1)}


@pytest.mark.parametrize("opened", _FACES)
@pytest.mark.parametrize("runs", _RUNS)
def test_binary_drawn(benchmark: BenchmarkFixture, naskh: tuple[bytes, Corpus], runs: int, opened: Callable[[bytes], Callable[[], Binary]]) -> None:
    """Moves each glyph outline of shaped corpus runs to its placed position, a cold face drawing every glyph through HarfBuzz into an empty outline cache on every call and a warm one reading its cache, each outline spanning its glyph's extent at its pen position."""
    data, corpus = naskh
    binary, supplied = Binary(data=data), opened(data)
    shaped = tuple(binary.shaped(text, language="fa") for text in _texts(corpus, runs))

    def run() -> tuple[tuple[tuple[tuple[Point, ...], ...], ...], ...]:
        return tuple(map(supplied().drawn, shaped))

    extents = tuple(bounds(outline) for outlines in benchmark(run) for outline in outlines)
    assert extents == tuple(None if (box := binary.extent(placed.glyph)) is None else box.shifted(placed.x, placed.y) for item in shaped for placed in item.placed)
    benchmark.extra_info |= {"digest": digest_bytes(msgspec.json.encode(extents)), **counted(run, calls=8), **traced(run)}


# --- [MEMORY]


@pytest.mark.parametrize(
    "repeats",
    [
        pytest.param(50, id="peak", marks=pytest.mark.limit_memory("16 MB")),
        pytest.param(50, id="leaks", marks=pytest.mark.limit_leaks("0 B", filter_fn=fixture_cache_filter())),
        pytest.param(50, id="objects", marks=pytest.mark.limit_leaked_objects()),
    ],
)
def test_binary_shaped_memory(naskh: tuple[bytes, Corpus], repeats: int) -> None:
    """Shapes corpus lines through one warm binary repeatedly, every pass equal to the first and nothing it allocates kept."""
    data, corpus = naskh
    shaped, texts = partial(Binary(data=data).shaped, language="fa"), _texts(corpus, 100)
    expected = tuple(map(shaped, texts))
    assert all(tuple(map(shaped, texts)) == expected for _ in range(repeats))
