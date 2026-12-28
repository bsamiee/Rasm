"""Graph walks checked against an independent transitive closure."""

from functools import reduce
import sys

from expression.collections import Block
from hypothesis import given, strategies

from rasm.records.traversal import reachable

# --- [TESTS] ----------------------------------------------------------------------------


def test_reachable_walks_dfs_preorder_deduplicating_diamonds_cycles_and_duplicate_seeds() -> None:
    """`reachable` visits nodes in child-order DFS preorder, yields each node once at first reach, and terminates on self-loops and cycles."""
    assert reachable((), lambda _node: ()) == Block(())

    graph: dict[str, tuple[str, ...]] = {"a": ("b", "c"), "b": ("d", "a"), "c": ("d", "e"), "d": ("d",), "e": ("b",), "f": ("c", "g"), "g": ()}
    assert reachable(("a", "a", "f"), graph.__getitem__) == Block(("a", "b", "d", "c", "e", "f", "g"))
    assert reachable(("g",), graph.__getitem__) == Block(("g",))


@given(size=strategies.integers(min_value=0, max_value=12), data=strategies.data())
def test_reachable_matches_exact_graph_reachability_without_duplicates(size: int, data: strategies.DataObject) -> None:
    """On arbitrary directed graphs with cycles and self-loops, `reachable` visits the exact transitive closure of `seeds` with zero duplicates."""
    nodes = tuple(range(size))
    neighbors = strategies.lists(strategies.sampled_from(nodes), max_size=4).map(tuple) if nodes else strategies.just(())
    edges = {node: data.draw(neighbors) for node in nodes}
    seeds = data.draw(neighbors)

    walked = reachable(seeds, edges.__getitem__)
    visited = frozenset(walked)
    assert len(walked) == len(visited)

    closure = reduce(lambda known, _: known | frozenset(neighbor for node in known for neighbor in edges[node]), nodes, frozenset(seeds))
    assert visited == closure


def test_reachable_handles_chain_deeper_than_twice_recursion_limit() -> None:
    """`reachable` walks chains deeper than `2 * sys.getrecursionlimit()` iteratively without hitting `RecursionError`."""
    depth = 2 * sys.getrecursionlimit() + 50
    walked = reachable((0,), lambda node: range(node + 1, min(node + 2, depth)))
    assert tuple(walked) == tuple(range(depth))
