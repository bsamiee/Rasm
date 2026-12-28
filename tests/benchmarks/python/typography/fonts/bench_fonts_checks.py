"""`rasm.fonts.checks`: the geometric checks of a built face against its original and its texts, which a designer waits for after each build."""

import msgspec

from rasm.fonts.builds import Build
from rasm.fonts.checks import Check, checked, Finding
from rasm.fonts.faces import Face
from rasm.fonts.opentype import OpenTypeFont
from rasm.testing.bench import BenchmarkFixture, digest_bytes, traced
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_font_checked(benchmark: BenchmarkFixture, probe: tuple[OpenTypeFont, Face], build: Build) -> None:
    """Runs the checks that measure outlines, each round on fresh fonts with nothing shaped or measured yet, equal inputs giving equal findings."""
    original, face = probe
    geometry = (Check.MARK_CLEARANCE, Check.LETTER_CLEARANCE, Check.MARK_LINE, Check.JOINS, Check.LINE_METRICS, Check.DOTS)

    def run() -> tuple[Finding, ...]:
        return settled(checked(OpenTypeFont(data=build.font.data), face, original=OpenTypeFont(data=original.data), checks=geometry))

    findings = benchmark(run)
    assert findings == run()
    benchmark.extra_info |= {"digest": digest_bytes(msgspec.json.encode(findings)), **traced(run)}
