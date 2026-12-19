"""`rasm.typography.rules.plans`: each costly rule of a face's plan applied to the source every rule before it leaves, and the vertical metrics the plan measures on the constructed face."""

from functools import partial, reduce
from itertools import takewhile

import msgspec
import pytest

from rasm.records.stores import content_hash
from rasm.testing.bench import BenchmarkFixture, counted, digest_bytes, traced
from rasm.testing.outcomes import settled
from rasm.typography.builds import Construction
from rasm.typography.faces.declaration import Face
from rasm.typography.faces.glyphs import Letter, Ligature, Source, VerticalMetrics
from rasm.typography.faces.importing import imported
from rasm.typography.faces.joining import Joinings
from rasm.typography.rules.anchors import Anchors
from rasm.typography.rules.fits import Outlines
from rasm.typography.rules.joins import Joins
from rasm.typography.rules.marks import Marks
from rasm.typography.rules.metrics import Metrics, Records
from rasm.typography.rules.plans import planned, Rules
from rasm.typography.rules.spacing import Spacing
from rasm.typography.shaping.corpus import Corpus
from rasm.typography.shaping.runs import Binary

# --- [CONSTANTS] ------------------------------------------------------------------------

_RULES = tuple(pytest.param(kind, id=f"rule={kind.__name__.lower()}") for kind in (Outlines, Marks, Joins, Anchors, Spacing, Records))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _applied(original: Binary, joinings: Joinings, corpus: Corpus, source: Source, rule: Rules, /) -> Source:
    return settled(rule.applied(source, original=original, corpus=corpus, joinings=joinings))


# --- [BENCHMARKS] -----------------------------------------------------------------------

# --- [TIMING]


@pytest.mark.parametrize("kind", _RULES)
def test_rules_planned(benchmark: BenchmarkFixture, face: Face, probe: tuple[bytes, Joinings, Corpus], kind: type[Rules]) -> None:
    """Applies one rule of the face's plan to the probe source every earlier rule leaves, every glyph it held kept and an anchor rule anchoring every letter and ligature."""
    data, joinings, corpus = probe
    original = Binary(data=data)
    plan = tuple(step for step in planned(face) if not isinstance(step, Metrics))
    rule = next(step for step in plan if isinstance(step, kind))
    prepared = reduce(partial(_applied, original, joinings, corpus), takewhile(lambda step: step is not rule, plan), settled(imported(original, face, joinings)))

    def run() -> Source:
        return _applied(Binary(data=data), joinings, corpus, msgspec.structs.replace(prepared), rule)

    applied = benchmark(run)
    assert prepared.named.keys() <= applied.named.keys()
    assert not isinstance(rule, Anchors) or all(glyph.anchors for glyph in applied.glyphs if isinstance(glyph.role, Letter | Ligature))
    benchmark.extra_info |= {"digest": content_hash(Source, applied.glyphs, applied.lookups, applied.metrics).hex(), **counted(run, calls=2), **traced(run)}


def test_metrics_measured(benchmark: BenchmarkFixture, face: Face, probe: tuple[bytes, Joinings, Corpus], built: Construction) -> None:
    """Measures the plan's vertical metrics on the constructed probe font over the corpus as construction does, each round on a fresh binary whose shaped extents are uncached, the metrics construction measured with win extents covering the typographic ones."""
    rule = next(step for step in planned(face) if isinstance(step, Metrics))

    def run() -> VerticalMetrics:
        return rule.measured(msgspec.structs.replace(built.source), corpus=probe[2], binary=Binary(data=built.font))

    vertical = benchmark(run)
    assert vertical == built.source.metrics
    assert vertical.win_ascent >= vertical.ascender > 0 > vertical.descender >= -vertical.win_descent
    benchmark.extra_info |= {"digest": digest_bytes(msgspec.json.encode(vertical)), **counted(run, calls=2)}
