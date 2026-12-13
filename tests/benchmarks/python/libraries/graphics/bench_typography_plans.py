"""`rasm.typography.rules.plans`: each costly rule of a face's plan applied to the source every rule before it leaves, and the vertical metrics the plan measures on the constructed face."""

from functools import partial, reduce

import msgspec
import pytest

from rasm.records import content_hash
from rasm.testing import settled
from rasm.testing.bench import BenchmarkFixture, counted, digest_bytes, fixture_cache_filter, traced
from rasm.typography.builds import Construction
from rasm.typography.faces.declaration import Face
from rasm.typography.faces.glyphs import Joinings, Letter, Ligature, Source, VerticalMetrics
from rasm.typography.faces.importing import imported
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


def _applied(probe: tuple[bytes, Joinings, Corpus], source: Source, rule: Rules, /) -> Source:
    """Applies one plan rule as construction does, to a copy of the source whose glyph caches are empty and over an original whose outline and shaping caches are empty."""
    data, joinings, corpus = probe
    return settled(rule.applied(msgspec.structs.replace(source), original=Binary(data=data), corpus=corpus, joinings=joinings))


def _prepared(face: Face, probe: tuple[bytes, Joinings, Corpus], kind: type[Rules], /) -> tuple[Source, Rules]:
    """Returns the first plan rule of a kind with the imported probe source every plan rule before it leaves."""
    plan = tuple(step for step in planned(face) if not isinstance(step, Metrics))
    index = next(index for index, step in enumerate(plan) if isinstance(step, kind))
    return reduce(partial(_applied, probe), plan[:index], settled(imported(probe[0], face, probe[1]))), plan[index]


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(scope="module")
def anchoring(face: Face, probe: tuple[bytes, Joinings, Corpus]) -> tuple[Source, Rules]:
    """Returns the plan's anchor rule with the source every earlier rule leaves, built outside the memory budgets that read it."""
    return _prepared(face, probe, Anchors)


# --- [BENCHMARKS] -----------------------------------------------------------------------

# --- [TIMING]


@pytest.mark.parametrize("kind", _RULES)
def test_rules_planned(benchmark: BenchmarkFixture, face: Face, probe: tuple[bytes, Joinings, Corpus], kind: type[Rules]) -> None:
    """Applies one rule of the face's plan to the probe source every earlier rule leaves, every glyph it held kept and an anchor rule anchoring every letter and ligature."""
    prepared, rule = _prepared(face, probe, kind)
    run = partial(_applied, probe, prepared, rule)
    applied = benchmark(run)
    assert set(prepared.named) <= set(applied.named)
    assert not isinstance(rule, Anchors) or all(glyph.anchors for glyph in applied.glyphs if isinstance(glyph.role, Letter | Ligature))
    benchmark.extra_info |= {"digest": content_hash(Source, applied.glyphs, applied.lookups, applied.metrics).hex(), **counted(run, calls=2), **traced(run)}


def test_metrics_measured(benchmark: BenchmarkFixture, face: Face, probe: tuple[bytes, Joinings, Corpus], built: Construction) -> None:
    """Measures the plan's vertical metrics on the constructed probe font over the corpus as construction does, each round on a fresh binary whose shaped extents are uncached, the metrics construction measured with win extents covering the typographic ones."""
    rule = next(step for step in planned(face) if isinstance(step, Metrics))

    def run() -> VerticalMetrics:
        return rule.measured(built.source, corpus=probe[2], binary=Binary(data=built.font))

    vertical = benchmark(run)
    assert vertical == built.source.metrics
    assert vertical.win_ascent >= vertical.ascender > 0 > vertical.descender >= -vertical.win_descent
    benchmark.extra_info |= {"digest": digest_bytes(msgspec.json.encode(vertical)), **counted(run, calls=2)}


# --- [MEMORY]


@pytest.mark.parametrize(
    "repeats",
    [
        pytest.param(10, id="peak", marks=pytest.mark.limit_memory("32 MB")),
        pytest.param(10, id="leaks", marks=pytest.mark.limit_leaks("0 B", filter_fn=fixture_cache_filter())),
        pytest.param(10, id="objects", marks=pytest.mark.limit_leaked_objects()),
    ],
)
def test_rules_planned_memory(probe: tuple[bytes, Joinings, Corpus], anchoring: tuple[Source, Rules], repeats: int) -> None:
    """Applies the plan's anchor rule to the source every earlier rule leaves repeatedly, every pass equal to the first and nothing it allocates kept."""
    expected = _applied(probe, *anchoring)
    assert all(_applied(probe, *anchoring) == expected for _ in range(repeats))
