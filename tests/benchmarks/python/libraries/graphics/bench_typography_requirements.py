"""`rasm.typography.requirements`: the geometric requirements a check measures over the constructed probe face, its original, and the corpus."""

from expression import NOTHING
import msgspec
import pytest

from rasm.testing import settled
from rasm.testing.bench import BenchmarkFixture, counted, digest_bytes, traced
from rasm.typography.builds import Construction
from rasm.typography.faces.declaration import Face
from rasm.typography.faces.glyphs import Joinings
from rasm.typography.requirements import Identity, LineMetrics, MarkClearance, MarkLine, PartClearance, requirements, Requirements, Seam
from rasm.typography.shaping.corpus import Corpus
from rasm.typography.shaping.runs import Binary

# --- [CONSTANTS] ------------------------------------------------------------------------

_REQUIREMENTS = tuple(pytest.param(kind, id=f"requirement={kind.__struct_config__.tag}") for kind in (MarkClearance, PartClearance, MarkLine, Seam, LineMetrics, Identity))

# --- [BENCHMARKS] -----------------------------------------------------------------------

# --- [TIMING]


@pytest.mark.parametrize("kind", _REQUIREMENTS)
def test_requirement_measured(benchmark: BenchmarkFixture, face: Face, probe: tuple[bytes, Joinings, Corpus], built: Construction, kind: type[Requirements]) -> None:
    """Measures one requirement of the face over its build and original as `verified` does, each round on fresh binaries whose shaped extents, outlines, and pieces are uncached, equal inputs giving equal breaches."""
    data, joinings, corpus = probe
    compiled, requirement = settled(built.compiled()), next(held for held in requirements(face) if isinstance(held, kind))

    def run() -> tuple[tuple[str, float | str, float | str], ...]:
        return requirement.measured(Binary(data=compiled), original=Binary(data=data), corpus=corpus, joinings=joinings, coverage=face.genre.coverage, approved=NOTHING)

    breaches = benchmark(run)
    assert breaches == run()
    benchmark.extra_info |= {"digest": digest_bytes(msgspec.json.encode(breaches)), **counted(run, calls=2), **traced(run)}
