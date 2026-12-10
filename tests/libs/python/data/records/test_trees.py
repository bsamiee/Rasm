"""Keyed owner tree diff/merge/transfer/revert algebraic laws, deep trees, and iterative graph reachability."""

from collections.abc import Hashable
import sys

from expression import NOTHING, Some
from expression.collections import Block
from hypothesis import given, strategies
import pytest

from rasm_records import Deleted, diff, Inserted, merge, Moved, Owner, Place, reached, Reparametrized, revert, transfer, Tree

# --- [CONSTANTS] ------------------------------------------------------------------------

_KEYS = ("k0", "k1", "k2", "k3", "k4", "k5", "k6")
_FIELDS = ("a", "b", "c")

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [GENERATORS]


@strategies.composite
def _trees(draw: strategies.DrawFn) -> Tree[int, str, str]:
    active = draw(strategies.permutations(_KEYS).map(lambda order: order[: draw(strategies.integers(min_value=0, max_value=len(_KEYS)))]))
    children: dict[str | None, list[str]] = {None: []}
    for index, key in enumerate(active):
        parent = draw(strategies.sampled_from((None, *active[:index])))
        children.setdefault(parent, []).append(key)
        children.setdefault(key, [])
    rows = tuple(
        (key, Owner(rows=tuple(draw(strategies.dictionaries(strategies.sampled_from(_FIELDS), strategies.integers(min_value=-5, max_value=5), max_size=3)).items()), children=tuple(children[key])))
        for key in active
    )
    return Tree(roots=tuple(children[None]), rows=rows)


def _canonical[V, K: Hashable, N: Hashable](tree: Tree[V, K, N]) -> tuple[tuple[K, ...], dict[K, tuple[dict[N, V], tuple[K, ...]]]]:
    return (tree.roots, {key: (dict(owner.values), owner.children) for key, owner in tree.owners.items()})


# --- [DIFF_AND_MERGE]


@given(before=_trees(), after=_trees())
def test_tree_diff_and_merge_satisfy_identity_and_exact_reconstruction_laws(before: Tree[int, str, str], after: Tree[int, str, str]) -> None:
    """`diff(t, t) == ()`, `merge(t, ()) == t`, and `merge(before, diff(before, after))` reconstructs `after`'s roots, children, places, and value maps for arbitrary keyed trees."""
    assert diff(before, before) == ()
    assert merge(before, ()) == before

    edits = diff(before, after)
    rebuilt = merge(before, edits)
    assert _canonical(rebuilt) == _canonical(after)
    assert rebuilt.places() == after.places()


def test_tree_diff_keeps_longest_matching_sibling_block_stationary() -> None:
    """Rotating one sibling to the front among four children moves only that sibling rather than rewriting the whole list."""
    owners = tuple((key, Owner[int, str, str]()) for key in ("a", "b", "c", "d"))
    before = Tree(roots=("a", "b", "c", "d"), rows=owners)
    after = Tree(roots=("d", "a", "b", "c"), rows=owners)

    edits = diff(before, after)
    assert edits == (Moved(key="d", before=Place(parent=NOTHING, index=3), place=Place(parent=NOTHING, index=0)),)
    assert _canonical(merge(before, edits)) == _canonical(after)


def test_tree_diff_handles_simultaneous_parent_delete_promotion_and_new_parent_adoption() -> None:
    """Deleting a parent while promoting its child and moving an existing sibling under a newly inserted parent reconstructs the target tree cleanly."""
    before = Tree(roots=("old_parent", "mover"), rows=(("old_parent", Owner(rows=(("x", 1),), children=("promoted",))), ("promoted", Owner(rows=(("x", 2),))), ("mover", Owner(rows=(("x", 3),)))))
    after = Tree(
        roots=("new_parent", "promoted"),
        rows=(("new_parent", Owner(rows=(("x", 9),), children=("mover", "fresh"))), ("mover", Owner(rows=(("x", 30),))), ("fresh", Owner(rows=(("x", 4),))), ("promoted", Owner(rows=(("x", 2),)))),
    )
    edits = diff(before, after)
    assert any(isinstance(edit, Deleted) and edit.key == "old_parent" for edit in edits)
    assert any(isinstance(edit, Inserted) and edit.key == "new_parent" for edit in edits)
    assert any(isinstance(edit, Moved) and edit.key == "mover" and edit.place == Place(parent=Some("new_parent"), index=0) for edit in edits)
    assert _canonical(merge(before, edits)) == _canonical(after)


def test_tree_diff_respects_custom_value_equality_tolerance() -> None:
    """Custom `equal` predicates suppress value changes within tolerance and emit `Reparametrized` strictly outside tolerance."""
    before = Tree(roots=("n",), rows=(("n", Owner(rows=(("near", 10), ("far", 10)))),))
    after = Tree(roots=("n",), rows=(("n", Owner(rows=(("near", 11), ("far", 15)))),))

    edits = diff(before, after, equal=lambda left, right: abs(left - right) <= 1)
    assert edits == (Reparametrized(key="n", prior=(("far", 10),), later=(("far", 15),)),)


def test_tree_diff_and_merge_handle_chains_deeper_than_twice_recursion_limit() -> None:
    """Deep linear trees exceeding `2 * sys.getrecursionlimit()` diff and merge iteratively without `RecursionError`."""
    depth = 2 * sys.getrecursionlimit() + 50
    before_rows = tuple((i, Owner(rows=(("v", i),), children=((i + 1,) if i + 1 < depth else ()))) for i in range(depth))
    after_rows = (*before_rows[:-1], (depth - 1, Owner(rows=(("v", -1),), children=(depth,))), (depth, Owner(rows=(("v", depth),))))
    before = Tree(roots=(0,), rows=before_rows)
    after = Tree(roots=(0,), rows=after_rows)

    edits = diff(before, after)
    assert len(edits) == 2
    assert _canonical(merge(before, edits)) == _canonical(after)


# --- [JOIN_AND_MERGE]


def test_tree_joined_and_merged_enforce_asymmetric_precedence() -> None:
    """`Tree.joined` concatenates roots in order; `Tree.merged` keeps `self` root order first while letting `other` win on shared owners' children and shared value keys."""
    assert Tree[int, str, str].joined(()) == Tree(roots=(), rows=())

    left = Tree(roots=("a", "b"), rows=(("a", Owner(rows=(("x", 1), ("keep", 10)), children=("c",))), ("b", Owner()), ("c", Owner())))
    right = Tree(roots=("b", "d"), rows=(("a", Owner(rows=(("x", 2), ("added", 20)), children=("d",))), ("b", Owner()), ("d", Owner())))

    joined = Tree.joined((left, right))
    assert joined.roots == ("a", "b", "b", "d")
    assert joined.owners["a"].children == ("d",)

    merged = left.merged(right)
    swapped = right.merged(left)
    assert merged.roots == ("a", "b", "d")
    assert swapped.roots == ("b", "d", "a")
    assert merged.owners["a"].children == ("d",)
    assert dict(merged.owners["a"].values) == {"x": 2, "keep": 10, "added": 20}
    assert swapped.owners["a"].children == ("c",)
    assert dict(swapped.owners["a"].values) == {"x": 1, "keep": 10, "added": 20}


# --- [TRANSFER_AND_REVERT]


@given(target=_trees(), source=_trees())
def test_transfer_updates_only_shared_owners_and_shared_value_names(target: Tree[int, str, str], source: Tree[int, str, str]) -> None:
    """`transfer(target, source)` never adds or deletes owners, children, or unshared value keys, updating solely values whose owner and field name exist in both trees."""
    edits = transfer(target, source)
    result = merge(target, edits)

    assert result.roots == target.roots
    assert result.owners.keys() == target.owners.keys()
    for key, target_owner in target.owners.items():
        result_owner = result.owners[key]
        assert result_owner.children == target_owner.children
        assert result_owner.values.keys() == target_owner.values.keys()
        source_values = source.owners.get(key, Owner[int, str, str]()).values
        for name, target_value in target_owner.values.items():
            assert result_owner.values[name] == source_values.get(name, target_value)


@given(
    before=_trees(),
    source=_trees(),
    user_edits=strategies.dictionaries(
        strategies.sampled_from(_KEYS), strategies.dictionaries(strategies.sampled_from(_FIELDS), strategies.integers(min_value=-10, max_value=10), max_size=3), max_size=4
    ),
)
def test_revert_undoes_untouched_applied_values_while_preserving_post_apply_user_edits(before: Tree[int, str, str], source: Tree[int, str, str], user_edits: dict[str, dict[str, int]]) -> None:
    """`revert(current, applied)` restores prior values strictly where `current` still equals `applied.after` and leaves every post-apply user edit intact."""
    applied = transfer(before, source)
    after = merge(before, applied)
    applied_by_key = {edit.key: edit for edit in applied}

    current_rows = tuple(
        (key, Owner(rows=tuple((dict(owner.values) | {name: val for name, val in user_edits.get(key, {}).items() if name in owner.values}).items()), children=owner.children))
        for key, owner in after.rows
    )
    current = Tree(roots=after.roots, rows=current_rows)

    reverted = merge(current, revert(current, applied))
    for key, current_owner in current.owners.items():
        edit = applied_by_key.get(key)
        for name, current_value in current_owner.values.items():
            if edit is not None and name in edit.after and current_value == edit.after[name]:
                assert reverted.owners[key].values[name] == edit.before[name]
            else:
                assert reverted.owners[key].values[name] == current_value


def test_revert_skips_deleted_owners_and_honors_custom_equality() -> None:
    """`revert` ignores applied edits whose owner was deleted from `current` and uses the supplied `equal` predicate."""
    applied = (Reparametrized(key="gone", prior=(("x", 1),), later=(("x", 10),)), Reparametrized(key="kept", prior=(("a", 0), ("b", 0)), later=(("a", 10), ("b", 10))))
    current = Tree(roots=("kept",), rows=(("kept", Owner(rows=(("a", 11), ("b", 20)))),))
    undone = revert(current, applied, equal=lambda left, right: abs(left - right) <= 1)
    assert undone == (Reparametrized(key="kept", prior=(("a", 10),), later=(("a", 0),)),)


# --- [WALKS]


def test_reached_walks_dfs_preorder_deduplicating_diamonds_cycles_and_duplicate_seeds() -> None:
    """`reached` visits nodes in child-order DFS preorder, yields each node once at first reach, and terminates on self-loops and cycles."""
    assert reached((), lambda _node: ()) == Block(())

    graph: dict[str, tuple[str, ...]] = {"a": ("b", "c"), "b": ("d", "a"), "c": ("d", "e"), "d": ("d",), "e": ("b",), "f": ("c", "g"), "g": ()}
    assert reached(("a", "a", "f"), lambda node: graph[node]) == Block(("a", "b", "d", "c", "e", "f", "g"))


@given(size=strategies.integers(min_value=0, max_value=12), data=strategies.data())
def test_reached_matches_exact_graph_reachability_without_duplicates(size: int, data: strategies.DataObject) -> None:
    """On arbitrary directed graphs with cycles and self-loops, `reached` visits the exact transitive closure of `seeds` with zero duplicates."""
    nodes = tuple(range(size))
    edges = {node: tuple(data.draw(strategies.lists(strategies.sampled_from(nodes), max_size=4))) for node in nodes} if nodes else {}
    seeds = tuple(data.draw(strategies.lists(strategies.sampled_from(nodes), max_size=4))) if nodes else ()

    walked = reached(seeds, lambda node: edges[node])
    assert len(walked) == len(frozenset(walked))

    closure = set(seeds)
    frontier = list(seeds)
    while frontier:
        current = frontier.pop()
        for neighbor in edges[current]:
            if neighbor not in closure:
                closure.add(neighbor)
                frontier.append(neighbor)
    assert frozenset(walked) == closure


def test_reached_handles_chain_deeper_than_twice_recursion_limit() -> None:
    """`reached` walks chains deeper than `2 * sys.getrecursionlimit()` iteratively without hitting `RecursionError`."""
    depth = 2 * sys.getrecursionlimit() + 50
    walked = reached((0,), lambda node: (node + 1,) if node + 1 < depth else ())
    assert tuple(walked) == tuple(range(depth))


@pytest.mark.parametrize("bad_depth", [0, 1])
def test_reached_single_and_empty_seed_edges(bad_depth: int) -> None:
    """Empty and singleton acyclic graphs return exact zero- and one-node blocks."""
    seeds = tuple(range(bad_depth))
    assert tuple(reached(seeds, lambda _node: ())) == seeds
