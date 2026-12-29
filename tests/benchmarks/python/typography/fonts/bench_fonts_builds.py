"""`rasm.fonts.builds`: a face built from its original through import, every step, its UFO, and ufo2ft compilation, which a designer waits for after an edit."""

from io import BytesIO

lazy from fontTools.ttLib import TTFont

from rasm.fonts.builds import Build
from rasm.fonts.faces import Face
from rasm.fonts.opentype import OpenTypeFont
from rasm.testing.bench import BenchmarkFixture, digest_bytes, traced
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_built(benchmark: BenchmarkFixture, probe: tuple[OpenTypeFont, Face], build: Build) -> None:
    """Builds the probe face from a fresh original, equal inputs giving the session build's bytes."""
    original, face = probe

    def run() -> bytes:
        return settled(Build.from_font(OpenTypeFont(data=original.data), face)).font.data

    result = benchmark(run)
    assert result == build.font.data
    with TTFont(BytesIO(result)) as font:
        assert {*face.coverage.corpus.letters} <= (font.getBestCmap() or {}).keys()
        assert {"GDEF", "GPOS", "GSUB", "STAT"} <= {*font.keys()}
    benchmark.extra_info |= {"digest": digest_bytes(result), **traced(run)}
