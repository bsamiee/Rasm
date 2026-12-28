"""`rasm.typography.builds`: each costly step drawn on the source every step before it leaves, and a drawn source compiled and measured on its own text."""

import msgspec
import pytest

from rasm.records.hashes import content_hash
from rasm.testing.bench import BenchmarkFixture, counted, digest_bytes, traced
from rasm.testing.outcomes import settled
from rasm.typography.builds import Build, compiled, drawn, Step
from rasm.typography.compiled import CompiledFont
from rasm.typography.corpora import Corpus
from rasm.typography.faces import Face
from rasm.typography.sources.glyphs import Role, Source
from rasm.typography.sources.importing import imported

# --- [VALUES] ---------------------------------------------------------------------------

_STEPS = tuple(pytest.param(step, id=f"step={step}") for step in (Step.CLEANUP, Step.MARKS, Step.JOINS, Step.ANCHORS, Step.SPACING))

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("step", _STEPS)
def test_step_drawn(benchmark: BenchmarkFixture, face: Face, probe: tuple[bytes, Corpus], step: Step) -> None:
    """Draws one step on the source every earlier step leaves, every glyph it held kept and an anchor step anchoring every letter and ligature."""
    data, corpus = probe
    original = CompiledFont(data=data)
    steps = tuple(Step)
    prepared = settled(drawn(settled(imported(original, face)), original, corpus=corpus, steps=steps[: steps.index(step)]))

    def run() -> Source:
        return settled(drawn(msgspec.structs.replace(prepared), CompiledFont(data=data), corpus=corpus, steps=(step,)))

    source = benchmark(run)
    assert prepared.named.keys() <= source.named.keys()
    assert step is not Step.ANCHORS or all(glyph.anchors for glyph in source.glyphs if glyph.role in {Role.LETTER, Role.LIGATURE})
    benchmark.extra_info |= {"digest": content_hash(Source, source.glyphs, source.lookups, source.metrics).hex(), **counted(run, calls=2), **traced(run)}


def test_source_compiled(benchmark: BenchmarkFixture, face: Face, probe: tuple[bytes, Corpus], build: Build) -> None:
    """Compiles the drawn source and measures its vertical metrics on its own text, equal sources giving the session build's bytes and Windows metrics covering the line."""
    data, corpus = probe
    original = CompiledFont(data=data)
    source = settled(drawn(settled(imported(original, face)), original, corpus=corpus))

    def run() -> bytes:
        return settled(compiled(msgspec.structs.replace(source), corpus=corpus)).font.data

    result = benchmark(run)
    metrics = CompiledFont(data=result).metrics
    assert result == build.font.data
    assert metrics.win_ascent >= metrics.ascender > 0 > metrics.descender >= -metrics.win_descent
    benchmark.extra_info |= {"digest": digest_bytes(result), **counted(run, calls=2)}
