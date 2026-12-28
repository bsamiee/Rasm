"""`rasm.typography.checks`: the geometric checks of the built probe face against its original and the corpus."""

import msgspec
import pytest

from rasm.testing.bench import BenchmarkFixture, counted, digest_bytes, traced
from rasm.testing.outcomes import settled
from rasm.typography.builds import Build
from rasm.typography.checks import Check, checked, Finding
from rasm.typography.compiled import CompiledFont
from rasm.typography.corpora import Corpus
from rasm.typography.faces import Face

# --- [VALUES] ---------------------------------------------------------------------------

_CHECKS = tuple(pytest.param(check, id=f"check={check}") for check in (Check.MARK_CLEARANCE, Check.LETTER_CLEARANCE, Check.MARK_LINE, Check.JOINS, Check.LINE_METRICS, Check.DOTS))

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("check", _CHECKS)
def test_font_checked(benchmark: BenchmarkFixture, face: Face, probe: tuple[bytes, Corpus], build: Build, check: Check) -> None:
    """Runs one check over the build and its original, each round on fresh fonts whose shaped lines, outlines, and pieces are uncached, equal inputs giving equal findings."""
    data, corpus = probe

    def run() -> tuple[Finding, ...]:
        return settled(checked(CompiledFont(data=build.font.data), face, original=CompiledFont(data=data), corpus=corpus, checks=(check,)))

    findings = benchmark(run)
    assert findings == run()
    benchmark.extra_info |= {"digest": digest_bytes(msgspec.json.encode(findings)), **counted(run, calls=2), **traced(run)}
