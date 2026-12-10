"""Benchmarks for `rasm_records` keyed owner trees: multi-regime diff/merge, transfer/revert, and DAG reachability."""

from collections.abc import Hashable

import msgspec
import pytest
from rasm_records import diff, merge, reached, revert, transfer, Tree

from conftest import BenchmarkFixture
from fixtures.records import build_owner_tree, digest_bytes, mutate_owner_tree

# --- [OPERATIONS] -----------------------------------------------------------------------


def _canonical[V, K: Hashable, N: Hashable](tree: Tree[V, K, N]) -> tuple[tuple[K, ...], dict[K, tuple[dict[N, V], tuple[K, ...]]]]:
    return (tree.roots, {key: (dict(owner.values), owner.children) for key, owner in tree.owners.items()})


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize(
    "node_count,branching,mutation_ratio", [pytest.param(100, 4, 0.05, id="easy-100-5pct"), pytest.param(2500, 4, 0.35, id="hard-2500-35pct"), pytest.param(1500, 1, 0.10, id="deep-chain-1500")]
)
def test_bench_tree_diff_and_merge(benchmark: BenchmarkFixture, node_count: int, branching: int, mutation_ratio: float) -> None:
    """Measures `diff(before, after)` + `merge(before, edits)` across balanced, dense-edit, and deep-chain regimes."""
    before = build_owner_tree(node_count, branching)
    after = mutate_owner_tree(node_count, branching, mutation_ratio)

    def run() -> tuple[Tree[int, str, str], int, str]:
        edits = diff(before, after)
        rebuilt = merge(before, edits)
        return rebuilt, len(edits), digest_bytes(msgspec.json.encode(tuple(type(edit).__name__ for edit in edits)))

    rebuilt, edit_count, digest = benchmark(run)
    assert edit_count > 0
    assert len(digest) == 16
    assert _canonical(rebuilt) == _canonical(after)


@pytest.mark.parametrize("node_count,branching", [pytest.param(100, 4, id="easy-100"), pytest.param(2500, 4, id="hard-2500")])
def test_bench_tree_transfer_and_revert(benchmark: BenchmarkFixture, node_count: int, branching: int) -> None:
    """Measures value-only `transfer` -> `merge` -> `revert` round-trip across Easy and Hard owner trees."""
    target = build_owner_tree(node_count, branching, seed=137)
    source = mutate_owner_tree(node_count, branching, 0.30, seed=137)

    def run() -> tuple[Tree[int, str, str], int]:
        applied = transfer(target, source)
        updated = merge(target, applied)
        restored = merge(updated, revert(updated, applied))
        return restored, len(applied)

    restored, applied_count = benchmark(run)
    assert applied_count > 0
    assert _canonical(restored) == _canonical(target)


@pytest.mark.parametrize("node_count,branching", [pytest.param(100, 4, id="easy-100"), pytest.param(2500, 4, id="hard-2500")])
def test_bench_tree_reachability(benchmark: BenchmarkFixture, node_count: int, branching: int) -> None:
    """Measures iterative graph reachability (`reached`) over keyed owner adjacency."""
    tree = build_owner_tree(node_count, branching)
    adjacency = {key: owner.children for key, owner in tree.owners.items()}

    visited = benchmark(lambda: reached(tree.roots, lambda node: adjacency.get(node, ())))
    assert len(visited) == node_count
    assert len(digest_bytes(msgspec.json.encode(tuple(sorted(visited))))) == 16
