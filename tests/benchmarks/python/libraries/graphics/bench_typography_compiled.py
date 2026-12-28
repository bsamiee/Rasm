"""`rasm.typography.compiled`: HarfBuzz shaping of corpus runs and the placed outlines of shaped runs over a Text Naskh original, through a font each call opens cold or one held warm."""

from collections.abc import Callable
from copy import replace
from functools import partial
from itertools import cycle, islice, repeat, starmap

import msgspec
import pytest
lazy from uharfbuzz import Buffer, Face, Font, shape

from rasm.testing.bench import allocated, BenchmarkFixture, counted, digest_bytes, traced
from rasm.typography.compiled import CompiledFont, GlyphRun
from rasm.typography.sources.outlines import Outline

# --- [VALUES] ---------------------------------------------------------------------------

_RUNS = (pytest.param(1, id="runs=1"), pytest.param(400, id="runs=400"))
_FACES = (pytest.param(lambda data: partial(CompiledFont, data=data), id="face=cold"), pytest.param(lambda data: repeat(CompiledFont(data=data)).__next__, id="face=warm"))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _placements(run: GlyphRun, /) -> tuple[tuple[str, int, float, int, int], ...]:
    """Returns the glyph, cluster, advance, and mark offsets of each placed glyph, the record an independent shaper reproduces."""
    return tuple((glyph.name, glyph.cluster, glyph.x_advance, glyph.x_offset, glyph.y_offset) for glyph in run.glyphs)


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("opened", _FACES)
@pytest.mark.parametrize("runs", _RUNS)
def test_font_shaped(benchmark: BenchmarkFixture, naskh: CompiledFont, naskh_texts: tuple[tuple[str, str], ...], runs: int, opened: Callable[[bytes], Callable[[], CompiledFont]]) -> None:
    """Shapes corpus lines through a fresh or held face per batch, each with native glyph placements."""
    supplied, texts = opened(naskh.data), tuple(islice(cycle(naskh_texts), runs))

    def run() -> tuple[GlyphRun, ...]:
        shape = supplied().shaped
        return tuple(shape(text, language=language) for text, language in texts)

    placements = tuple(map(_placements, benchmark(run)))
    font = Font(Face(naskh.data, naskh.number))

    def shaped(text: str, language: str, /) -> tuple[tuple[str, int, float, int, int], ...]:
        buffer = Buffer()
        buffer.add_utf8(text.encode())
        buffer.guess_segment_properties()
        buffer.language = language
        shape(font, buffer, shapers=["ot"])
        return tuple(
            (font.glyph_to_string(info.codepoint), info.cluster, position.x_advance, position.x_offset, position.y_offset)
            for info, position in zip(buffer.glyph_infos, buffer.glyph_positions, strict=True)
        )

    assert placements == tuple(starmap(shaped, texts))
    benchmark.extra_info |= {"digest": digest_bytes(msgspec.json.encode(placements)), **counted(run, calls=8), **traced(run), **allocated(run, calls=1)}


@pytest.mark.parametrize("opened", _FACES)
@pytest.mark.parametrize("runs", _RUNS)
def test_run_outlined(benchmark: BenchmarkFixture, naskh: CompiledFont, naskh_runs: tuple[GlyphRun, ...], runs: int, opened: Callable[[bytes], Callable[[], CompiledFont]]) -> None:
    """Moves each outline point to its placed position with a fresh or warm HarfBuzz outline cache."""
    supplied, shaped = opened(naskh.data), tuple(islice(cycle(naskh_runs), runs))

    def run() -> tuple[tuple[Outline, ...], ...]:
        return tuple(map(supplied().outlines, shaped))

    outlines = tuple(*run_outlines for run_outlines in benchmark(run))
    assert tuple(outline.contours for outline in outlines) == tuple(
        tuple(tuple(replace(point, x=point.x + glyph.x, y=point.y + glyph.y) for point in contour) for contour in naskh.outline(glyph.name).contours) for item in shaped for glyph in item.glyphs
    )
    extents = tuple(outline.bounds for outline in outlines)
    benchmark.extra_info |= {"digest": digest_bytes(msgspec.json.encode(extents)), **counted(run, calls=8), **traced(run)}
