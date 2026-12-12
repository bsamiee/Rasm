"""Benchmarks for `rasm.typography` OpenType rule compilation: face import, `Anchors`, `Spacing`, and vertical `Metrics`."""

from io import BytesIO

from fontTools.ttLib import TTFont
import msgspec
import pytest

from rasm.records import content_hash
from rasm.testing import settled
from rasm.testing.bench import BenchmarkFixture, digest_bytes, fixture_cache_filter, memory_footprint, memory_footprint_budget
from rasm.testing.fonts import probe_font
from rasm.typography.faces.declaration import Face, TextNaskh
from rasm.typography.faces.glyphs import Joining, Letter, Ligature, Source
from rasm.typography.faces.importing import imported
from rasm.typography.rules.anchors import Anchors
from rasm.typography.rules.joins import Joins
from rasm.typography.rules.marks import Marks
from rasm.typography.rules.metrics import Metrics
from rasm.typography.rules.plans import planned
from rasm.typography.rules.spacing import Spacing
from rasm.typography.shaping.corpus import Corpus
from rasm.typography.shaping.runs import Binary

# --- [CONSTANTS] ------------------------------------------------------------------------

_NASKH_FACE = Face(family="BenchProbe", style="Regular", genre=TextNaskh())

# --- [OPERATIONS] -----------------------------------------------------------------------


def _probe(letter_count: int, *, with_features: bool) -> tuple[bytes, frozendict[int, tuple[Joining, str]], Corpus]:
    script = _NASKH_FACE.genre.script
    data, joinings, codes = probe_font(letter_count, with_features=with_features, required=(script.stem, script.head, script.teeth, script.dotted))
    chars = tuple(map(chr, codes))
    words = tuple("".join(chars[(offset + pos) % len(chars)] for pos in range(4)) for offset in range(len(chars)))
    marked = tuple(f"{word[0]}\u064e{word[1]}\u0650{word[2:]}" for word in words[: max(4, len(words) // 2)])
    corpus = Corpus(
        prose=frozendict({"fa": (" ".join(words[:6]), " ".join(words))}),
        marked=marked,
        annotated=(),
        deep=(),
        words=words,
        digits=(),
        punctuation=(),
        joins=words[:6],
        seam=(),
        zwnj=(),
        ligatures=("\u0644\u0627",) if with_features and 0x0644 in codes and 0x0627 in codes else (),
        letters=codes,
        vowel_stacks=(),
        stacks=(),
    )
    return data, frozendict({code: (Joining(kind), group) for code, (kind, group) in joinings.items()}), corpus


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("letter_count,with_features", [pytest.param(6, False, id="easy-6-bare"), pytest.param(22, True, id="hard-22-full-perso-arabic")])
def test_bench_typography_rules_anchors_and_spacing(benchmark: BenchmarkFixture, letter_count: int, *, with_features: bool) -> None:
    """Measures `imported` + `Anchors.applied` + `Spacing.applied` across minimal vs full Perso-Arabic probe fonts."""
    data, joinings, corpus = _probe(letter_count, with_features=with_features)
    rules = planned(_NASKH_FACE)
    anchors_rule = next(rule for rule in rules if isinstance(rule, Anchors))
    spacing_rule = next(rule for rule in rules if isinstance(rule, Spacing))
    binary = Binary(data=data)

    source = settled(imported(data, _NASKH_FACE, joinings))

    def run() -> Source:
        anchored = settled(anchors_rule.applied(source, original=binary, corpus=corpus, joinings=joinings))
        return settled(spacing_rule.applied(anchored, original=binary, corpus=corpus, joinings=joinings))

    spaced = benchmark(run)
    assert set(source.named) <= set(spaced.named)
    assert all(glyph.anchors for glyph in spaced.glyphs if isinstance(glyph.role, Letter | Ligature))
    assert spaced.lookups[: len(source.lookups)] == source.lookups
    assert len(spaced.lookups) > len(source.lookups)
    benchmark.extra_info["digest"] = content_hash(Source, spaced.glyphs, spaced.lookups).hex()


@pytest.mark.parametrize("letter_count,with_features", [pytest.param(6, False, id="easy-6-bare"), pytest.param(22, True, id="hard-22-full-perso-arabic")])
def test_bench_typography_metrics_measurement(benchmark: BenchmarkFixture, letter_count: int, *, with_features: bool) -> None:
    """Measures vertical `Metrics.measured` across Easy and Hard Perso-Arabic corpora."""
    data, joinings, corpus = _probe(letter_count, with_features=with_features)
    source = settled(imported(data, _NASKH_FACE, joinings))
    metrics_rule = next(rule for rule in planned(_NASKH_FACE) if isinstance(rule, Metrics))
    binary = Binary(data=TTFont(BytesIO(data)))

    vertical = benchmark(lambda: metrics_rule.measured(source, corpus=corpus, binary=binary))
    assert vertical.win_ascent > 0
    assert vertical.ascender > vertical.descender
    assert vertical.win_descent >= 0
    assert vertical.win_ascent >= vertical.ascender
    assert vertical.win_descent >= -vertical.descender
    benchmark.extra_info["digest"] = digest_bytes(msgspec.json.encode(vertical))


@pytest.mark.parametrize("glyph_count", [pytest.param(100, id="easy-100"), pytest.param(5000, id="hard-5000")])
def test_bench_typography_join_and_kashida_rules(benchmark: BenchmarkFixture, glyph_count: int) -> None:
    """Measures join geometry over a font's base forms and stylistic variants, including kashida."""
    data, joinings, _ = _probe(22, with_features=True)
    original = settled(imported(data, _NASKH_FACE, joinings))
    bases = tuple(glyph for glyph in original.glyphs if isinstance(glyph.role, Letter) and glyph.name.codes != (0x0640,))
    source = original.replaced(
        *(
            msgspec.structs.replace(base, name=msgspec.structs.replace(base.name, suffixes=(*base.name.suffixes, f"alt{index}")), codes=frozenset())
            for index in range(glyph_count - len(original.glyphs))
            for base in (bases[index % len(bases)],)
        )
    )
    rule = next(rule for rule in planned(_NASKH_FACE) if isinstance(rule, Joins))
    joined = benchmark(lambda: settled(rule.applied(source)))
    assert len(joined.glyphs) == glyph_count
    assert set(joined.named) == set(source.named)
    kashida = joined.named[joined.key(0x0640)]
    assert kashida.advance == pytest.approx(rule.length * source.upm)
    assert len(kashida.contours) == 1
    assert min(point.y for point in kashida.contours[0]) == 0
    assert joined.glyphs != source.glyphs
    benchmark.extra_info["digest"] = digest_bytes(msgspec.json.encode(joined.glyphs, order="deterministic"))


@pytest.mark.parametrize("letter_count", [pytest.param(6, id="easy-6"), pytest.param(22, id="hard-22")])
def test_bench_typography_mark_rules(benchmark: BenchmarkFixture, letter_count: int) -> None:
    """Measures production mark construction and positioning of recipe marks."""
    data, joinings, _ = _probe(letter_count, with_features=True)
    source = settled(imported(data, _NASKH_FACE, joinings))
    rule = next(rule for rule in planned(_NASKH_FACE) if isinstance(rule, Marks))
    marked = benchmark(lambda: settled(rule.applied(source, joinings=joinings)))
    expected = set(rule.script.recipes)
    assert expected <= set(marked.encoded)
    assert all(marked.named[marked.key(code)].contours for code in expected)
    assert all(marked.named[marked.key(code)].advance == 0 for code in expected)
    benchmark.extra_info["digest"] = digest_bytes(msgspec.json.encode(tuple(marked.named[marked.key(code)] for code in sorted(expected)), order="deterministic"))


# --- [MEMORY_GATES] ---------------------------------------------------------------------


@pytest.fixture
def anchor_batch() -> tuple[Source, Source, Anchors, Corpus, Binary]:
    """Warms anchor-rule dependencies before the native-memory trace begins."""
    memory_footprint()
    data, joinings, corpus = _probe(6, with_features=True)
    binary = Binary(data=data)
    source = settled(imported(data, _NASKH_FACE, joinings))
    rule = next(rule for rule in planned(_NASKH_FACE) if isinstance(rule, Anchors))
    expected = settled(rule.applied(source, original=binary, corpus=corpus))
    return source, expected, rule, corpus, binary


@pytest.mark.parametrize(
    "budget",
    [
        pytest.param(16 * 1024**2, id="peak", marks=pytest.mark.limit_memory("16 MB")),
        pytest.param(16 * 1024**2, id="leaks", marks=pytest.mark.limit_leaks("0 B", filter_fn=fixture_cache_filter(memory_footprint))),
    ],
)
def test_mem_anchors_bounded_and_leak_free(anchor_batch: tuple[Source, Source, Anchors, Corpus, Binary], budget: int) -> None:
    """30 repeated anchor applications keep a bounded working set and stable geometry."""
    source, expected, rule, corpus, binary = anchor_batch
    with memory_footprint_budget(budget):
        for _ in range(30):
            assert settled(rule.applied(source, original=binary, corpus=corpus)) == expected
