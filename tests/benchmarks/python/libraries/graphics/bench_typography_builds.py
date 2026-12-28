"""`rasm.typography.builds`: a face built from its original through import, every step, its UFO, and ufo2ft compilation."""

from io import BytesIO

lazy from fontTools.ttLib import TTFont

from rasm.testing.bench import BenchmarkFixture, digest_bytes, traced
from rasm.testing.outcomes import settled
from rasm.typography.builds import Build, built
from rasm.typography.compiled import CompiledFont
from rasm.typography.corpora import Corpus
from rasm.typography.faces import Face

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_built(benchmark: BenchmarkFixture, face: Face, probe: tuple[bytes, Corpus], build: Build) -> None:
    """Builds the probe face from a fresh original, equal inputs giving the session build's bytes."""
    data, corpus = probe

    def run() -> bytes:
        return settled(built(CompiledFont(data=data), face, corpus=corpus)).font.data

    result = benchmark(run)
    assert result == build.font.data
    with TTFont(BytesIO(result)) as font:
        cmap = font.getBestCmap()
        assert cmap is not None
        assert set(corpus.letters) <= cmap.keys()
        assert {"GDEF", "GPOS", "GSUB", "STAT"} <= set(font.keys())
    benchmark.extra_info |= {"digest": digest_bytes(result), "font_bytes": len(result), **traced(run)}
