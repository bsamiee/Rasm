"""`rasm.fonts.builds`: a face built from its original through import, every step, its UFO, and ufo2ft compilation."""

from io import BytesIO

lazy from fontTools.ttLib import TTFont

from rasm.fonts.builds import Build, built
from rasm.fonts.faces import Face
from rasm.fonts.opentype import OpenTypeFont
from rasm.testing.bench import BenchmarkFixture, digest_bytes, traced
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_built(benchmark: BenchmarkFixture, probe: tuple[OpenTypeFont, Face], build: Build) -> None:
    """Builds the probe face from a fresh original, equal inputs giving the session build's bytes."""
    original, face = probe

    def run() -> bytes:
        return settled(built(OpenTypeFont(data=original.data), face)).font.data

    result = benchmark(run)
    assert result == build.font.data
    with TTFont(BytesIO(result)) as font:
        cmap = font.getBestCmap()
        assert cmap is not None
        assert set(face.coverage.corpus.letters) <= cmap.keys()
        assert {"GDEF", "GPOS", "GSUB", "STAT"} <= set(font.keys())
    benchmark.extra_info |= {"digest": digest_bytes(result), "font_bytes": len(result), **traced(run)}
