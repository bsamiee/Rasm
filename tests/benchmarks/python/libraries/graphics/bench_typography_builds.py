"""`rasm.typography.builds`: a face constructed from its original through every rule of its plan, its UFO, and ufo2ft compilation into bytes."""

from io import BytesIO
from pathlib import Path

from fontTools.ttLib import TTFont

from rasm.testing import settled
from rasm.testing.bench import BenchmarkFixture, digest_bytes, traced
from rasm.typography.builds import constructed, Construction
from rasm.typography.faces.declaration import Face
from rasm.typography.faces.glyphs import Joinings
from rasm.typography.shaping.corpus import Corpus
from rasm.typography.shaping.runs import Binary

# --- [BENCHMARKS] -----------------------------------------------------------------------

# --- [TIMING]


def test_constructed(benchmark: BenchmarkFixture, tmp_path: Path, face: Face, probe: tuple[bytes, Joinings, Corpus], built: Construction) -> None:
    """Constructs the probe face from a fresh original through import, every plan rule, its UFO, and ufo2ft compilation to bytes, equal inputs giving the session construction's bytes."""
    data, joinings, corpus = probe

    def build() -> bytes:
        return settled(constructed(Binary(data=data), face, corpus, cache=tmp_path).bind(Construction.compiled))

    compiled = benchmark(build)
    assert compiled == settled(built.compiled())
    with TTFont(BytesIO(compiled)) as font:
        assert set(joinings) <= set(font.getBestCmap())
        assert {"GDEF", "GPOS", "GSUB", "STAT"} <= set(font.keys())
    benchmark.extra_info |= {"digest": digest_bytes(compiled), "font_bytes": len(compiled), **traced(build)}
