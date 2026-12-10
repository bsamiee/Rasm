"""Benchmarks for `rasm_records` keyed owner trees: multi-regime diff/merge, transfer/revert, and DAG reachability."""

from collections.abc import Hashable

import msgspec
import pytest

from rasm.testing.bench import BenchmarkFixture, clear_type_lookup_cache, digest_bytes, fixture_cache_filter, fixture_word, memory_footprint, memory_footprint_budget
from rasm_records import diff, merge, Owner, reached, revert, transfer, Tree

# --- [TYPES] ----------------------------------------------------------------------------

type _Canonical[V, K, N] = tuple[tuple[K, ...], dict[K, tuple[dict[N, V], tuple[K, ...]]]]

# --- [OPERATIONS] -----------------------------------------------------------------------


def _owner_tree(node_count: int, branching: int, seed: int = 137) -> Tree[int, str, str]:
    """Builds a deterministic keyed `Tree` with `node_count` owners and `branching` fan-out."""
    fanout = max(1, branching)
    rows = tuple(
        (
            f"n{index:05d}",
            Owner(
                rows=(
                    ("x", (fixture_word(seed, index * 3) % 20_001) - 10_000),
                    ("y", (fixture_word(seed, index * 3 + 1) % 20_001) - 10_000),
                    ("z", fixture_word(seed, index * 3 + 2) % 4096),
                    ("rank", index),
                ),
                children=tuple(f"n{child:05d}" for child in range(index * fanout + 1, min(node_count, (index + 1) * fanout + 1))),
            ),
        )
        for index in range(node_count)
    )
    return Tree(roots=("n00000",) if node_count else (), rows=rows)


def _mutated_tree(base: Tree[int, str, str], mutation_ratio: float, seed: int = 137) -> Tree[int, str, str]:
    """Mutates a deterministic fraction of owner values, sibling orders, deletions, and insertions."""
    node_count = len(base.rows)
    step = max(1, round(1.0 / mutation_ratio))
    owners = base.owners
    deleted = frozenset(f"n{index:05d}" for index in range(step, node_count, step * 5) if not owners[f"n{index:05d}"].children)

    def changed(index: int, owner: Owner[int, str, str], /) -> Owner[int, str, str]:
        children = tuple(child for child in owner.children if child not in deleted)
        rotated = (children[-1], *children[:-1]) if len(children) >= 2 and index % step == 0 else children
        values = tuple((name, val + (index % 7) + 1 if name == "x" and index % step == 0 else val) for name, val in owner.rows)
        return Owner(rows=values, children=(*rotated, *((f"ins{index:05d}",) if index % (step * 4) == 0 else ())))

    updated_rows = tuple((key, changed(index, owner)) for index, (key, owner) in enumerate(base.rows) if key not in deleted)
    extra_rows = tuple(
        (f"ins{index:05d}", Owner(rows=(("x", (fixture_word(seed + 997, slot) % 500) + 1), ("y", 0), ("z", 1), ("rank", -1))))
        for slot, index in enumerate(index for index, (key, _) in enumerate(base.rows) if key not in deleted and index % (step * 4) == 0)
    )
    return Tree(roots=tuple(root for root in base.roots if root not in deleted), rows=(*updated_rows, *extra_rows))


def _canonical[V, K: Hashable, N: Hashable](tree: Tree[V, K, N]) -> _Canonical[V, K, N]:
    return (tree.roots, {key: (dict(owner.values), owner.children) for key, owner in tree.owners.items()})


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize(
    "node_count,branching,mutation_ratio", [pytest.param(100, 4, 0.05, id="easy-100-5pct"), pytest.param(2500, 4, 0.35, id="hard-2500-35pct"), pytest.param(1500, 1, 0.10, id="deep-chain-1500")]
)
def test_bench_tree_diff_and_merge(benchmark: BenchmarkFixture, node_count: int, branching: int, mutation_ratio: float) -> None:
    """Measures `diff(before, after)` + `merge(before, edits)` across balanced, dense-edit, and deep-chain regimes."""
    before = _owner_tree(node_count, branching)
    after = _mutated_tree(before, mutation_ratio)

    def run() -> Tree[int, str, str]:
        return merge(before, diff(before, after))

    rebuilt = benchmark(run)
    assert _canonical(rebuilt) == _canonical(after)
    benchmark.extra_info["digest"] = digest_bytes(msgspec.json.encode(_canonical(rebuilt), order="deterministic"))


@pytest.mark.parametrize("node_count,branching", [pytest.param(100, 4, id="easy-100"), pytest.param(2500, 4, id="hard-2500")])
def test_bench_tree_transfer_and_revert(benchmark: BenchmarkFixture, node_count: int, branching: int) -> None:
    """Measures value-only `transfer` -> `merge` -> `revert` round-trip across Easy and Hard owner trees."""
    target = _owner_tree(node_count, branching, seed=137)
    source = _mutated_tree(target, 0.30, seed=137)

    def run() -> tuple[Tree[int, str, str], Tree[int, str, str]]:
        applied = transfer(target, source)
        updated = merge(target, applied)
        return updated, merge(updated, revert(updated, applied))

    updated, restored = benchmark(run)
    assert _canonical(restored) == _canonical(target)
    new = source.owners
    expected = {
        key: (dict(owner.values) | {name: value for name, value in new[key].values.items() if name in owner.values}, owner.children) if key in new else (dict(owner.values), owner.children)
        for key, owner in target.rows
    }
    assert _canonical(updated) == (target.roots, expected)
    assert _canonical(updated) != _canonical(target)
    benchmark.extra_info["digest"] = digest_bytes(msgspec.json.encode(_canonical(updated), order="deterministic"))


@pytest.mark.parametrize("node_count,branching", [pytest.param(100, 4, id="easy-100"), pytest.param(2500, 4, id="hard-2500")])
def test_bench_tree_reachability(benchmark: BenchmarkFixture, node_count: int, branching: int) -> None:
    """Measures iterative graph reachability (`reached`) over keyed owner adjacency."""
    tree = _owner_tree(node_count, branching)
    adjacency = {key: owner.children for key, owner in tree.owners.items()}

    visited = benchmark(lambda: reached(tree.roots, lambda node: adjacency.get(node, ())))
    assert len(visited) == node_count
    assert frozenset(visited) == frozenset(tree.owners)
    benchmark.extra_info["digest"] = digest_bytes(msgspec.json.encode(tuple(sorted(visited))))


@pytest.mark.parametrize("count", [pytest.param(100, id="easy-100"), pytest.param(10_000, id="hard-10000")])
def test_bench_indexed_owner_upsert_diff_query(benchmark: BenchmarkFixture, count: int) -> None:
    """Measures production tree upsert, minimal edits, and queries by stable owner key."""
    before = _owner_tree(count, 4)
    changed = _mutated_tree(before, 0.10)
    keys = tuple(key for key, _ in changed.rows[::10])
    old = before.owners
    changes = Tree(roots=(), rows=tuple((key, owner) for key, owner in changed.rows if key not in old or owner != old[key]))
    wanted = changed.owners
    retained = Tree(roots=before.roots, rows=tuple((key, owner) for key, owner in before.rows if key in wanted))

    def run() -> tuple[Tree[int, str, str], tuple[int, ...]]:
        upserted = retained.merged(changes)
        rebuilt = merge(before, diff(before, upserted))
        index = rebuilt.owners
        return rebuilt, tuple(index[key].values["x"] for key in keys)

    rebuilt, values = benchmark(run)
    assert _canonical(rebuilt) == _canonical(changed)
    expected = changed.owners
    assert values == tuple(expected[key].values["x"] for key in keys)
    assert rebuilt.owners["n00000"].values["x"] != before.owners["n00000"].values["x"]
    benchmark.extra_info["digest"] = digest_bytes(msgspec.json.encode(values))


# --- [MEMORY_GATES] ---------------------------------------------------------------------


@pytest.fixture
def owner_trees() -> tuple[Tree[int, str, str], Tree[int, str, str], _Canonical[int, str, str]]:
    """Warms tree edits before the native-memory trace begins."""
    memory_footprint()
    before = _owner_tree(1000, 4)
    after = _mutated_tree(before, 0.25)
    merge(before, diff(before, after))
    return before, after, _canonical(after)


@pytest.mark.parametrize(
    "budget",
    [
        pytest.param(12 * 1024**2, id="peak", marks=pytest.mark.limit_memory("12 MB")),
        pytest.param(12 * 1024**2, id="leaks", marks=pytest.mark.limit_leaks("0 B", filter_fn=fixture_cache_filter(memory_footprint, clear_type_lookup_cache))),
    ],
)
def test_mem_tree_diff_merge_bounded_and_leak_free(owner_trees: tuple[Tree[int, str, str], Tree[int, str, str], _Canonical[int, str, str]], budget: int) -> None:
    """Repeated diff/merge preserves values and order while releasing transient allocations."""
    before, after, expected = owner_trees
    with memory_footprint_budget(budget, settle=clear_type_lookup_cache):
        for _ in range(50):
            assert _canonical(merge(before, diff(before, after))) == expected
