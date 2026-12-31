"""Laws of tree edits, value updates and their reversals, and deep trees."""

from collections.abc import Callable, Hashable
import sys

from expression import NOTHING, Some
from hypothesis import given, strategies
import pytest

from rasm.records.trees import Changed, Deleted, Inserted, Moved, Node, Position, Tree

# --- [VALUES] ---------------------------------------------------------------------------

_KEYS = strategies.sampled_from(tuple(f"k{n}" for n in range(7)))
_FIELDS = strategies.sampled_from(("a", "b", "c"))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _canonical[V, K: Hashable, N: Hashable](tree: Tree[V, K, N]) -> tuple[tuple[K, ...], dict[K, tuple[dict[N, V], tuple[K, ...]]]]:
    return (tree.roots, {key: (dict(node.values), node.children) for key, node in tree.nodes.items()})


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def edited_trees() -> tuple[Tree[int, str, str], Tree[int, str, str], tuple[tuple[str, ...], dict[str, tuple[dict[str, int], tuple[str, ...]]]]]:
    """Builds the 1,000-node trees and the expected projection, warming `diff` and `patched` before tracing."""
    fanout = 4
    keys = tuple(f"n{index:04d}" for index in range(1000))
    rows = tuple((key, Node(rows=(("a", index),), children=keys[index * fanout + 1 : (index + 1) * fanout + 1])) for index, key in enumerate(keys))
    before = Tree(roots=keys[:1], rows=rows)
    after = Tree(roots=keys[:1], rows=tuple((key, Node(rows=(("a", index + 1),), children=node.children[::-1]) if index % fanout == 0 else node) for index, (key, node) in enumerate(rows)))
    before.patched(before.diff(after))
    return before, after, _canonical(after)


@strategies.composite
def _trees(draw: strategies.DrawFn) -> Tree[int, str, str]:
    active = draw(strategies.lists(_KEYS, unique=True))
    parents = tuple((key, draw(strategies.sampled_from((None, *active[:index])))) for index, key in enumerate(active))
    values = strategies.dictionaries(_FIELDS, strategies.integers(min_value=-5, max_value=5))
    return Tree(
        roots=tuple(key for key, parent in parents if parent is None),
        rows=tuple((key, Node(rows=tuple(draw(values).items()), children=tuple(child for child, parent in parents if parent == key))) for key in active),
    )


# --- [TESTS] ----------------------------------------------------------------------------

# --- [EDITS]


@given(before=_trees(), after=_trees())
def test_tree_diff_and_patched_satisfy_identity_and_exact_reconstruction_laws(before: Tree[int, str, str], after: Tree[int, str, str]) -> None:
    """`diff(t, t) == ()`, `t.patched(()) == t`, and `before.patched(before.diff(after))` reconstructs `after`'s roots, children, places, and value maps for arbitrary keyed trees."""
    assert not before.diff(before)
    assert before.patched(()) == before

    edits = before.diff(after)
    rebuilt = before.patched(edits)
    assert _canonical(rebuilt) == _canonical(after)
    assert rebuilt.positions() == {
        key: Position(parent=parent, index=index) for parent, children in ((NOTHING, after.roots), *((Some(key), node.children) for key, node in after.rows)) for index, key in enumerate(children)
    }


@pytest.mark.parametrize("order,moves", [("dabc", (("d", 3, 0),)), ("fgdaceb", (("f", 5, 0), ("g", 6, 1), ("d", 3, 2), ("b", 1, 6)))], ids=["adjacent-run", "scattered-run-over-adjacent-pair"])
def test_tree_diff_moves_the_fewest_siblings(order: str, moves: tuple[tuple[str, int, int], ...]) -> None:
    """The longest run of siblings that keep their order stays, adjacent (`abc`) or not (`ace` over `fg`), and every other one moves once from its old index to its new."""
    nodes = tuple((key, Node[int, str, str]()) for key in sorted(order))
    before = Tree(roots=tuple(sorted(order)), rows=nodes)
    after = Tree(roots=tuple(order), rows=nodes)
    assert before.diff(after) == tuple(Moved(key=key, before=Position(parent=NOTHING, index=old), position=Position(parent=NOTHING, index=new)) for key, old, new in moves)


def test_tree_diff_handles_simultaneous_parent_delete_promotion_and_new_parent_adoption() -> None:
    """Deleting a parent while promoting its child and moving an existing sibling under a newly inserted parent reconstructs the target tree cleanly."""
    before = Tree(roots=("old_parent", "mover"), rows=(("old_parent", Node(rows=(("x", 1),), children=("promoted",))), ("promoted", Node(rows=(("x", 2),))), ("mover", Node(rows=(("x", 3),)))))
    after = Tree(
        roots=("new_parent", "promoted"),
        rows=(("new_parent", Node(rows=(("x", 9),), children=("mover", "fresh"))), ("mover", Node(rows=(("x", 30),))), ("fresh", Node(rows=(("x", 4),))), ("promoted", Node(rows=(("x", 2),)))),
    )
    edits = before.diff(after)
    first = Position(parent=NOTHING, index=0)
    second = Position(parent=NOTHING, index=1)
    assert edits == (
        Deleted(key="old_parent", position=first, rows=(("x", 1),)),
        Changed(key="mover", before={"x": 3}, after={"x": 30}),
        Inserted(key="new_parent", position=first, rows=(("x", 9),)),
        Moved(key="promoted", before=Position(parent=Some("old_parent"), index=0), position=second),
        Moved(key="mover", before=second, position=Position(parent=Some("new_parent"), index=0)),
        Inserted(key="fresh", position=Position(parent=Some("new_parent"), index=1), rows=(("x", 4),)),
    )
    assert _canonical(before.patched(edits)) == _canonical(after)


def test_tree_diff_respects_custom_value_equality_tolerance() -> None:
    """Custom `equal` predicates suppress value changes within tolerance and emit `Changed` strictly outside tolerance."""
    before = Tree(roots=("n",), rows=(("n", Node(rows=(("near", 10), ("far", 10)))),))
    after = Tree(roots=("n",), rows=(("n", Node(rows=(("near", 11), ("far", 15)))),))

    edits = before.diff(after, equal=lambda left, right: abs(left - right) <= 1)
    assert edits == (Changed(key="n", before={"far": 10}, after={"far": 15}),)


def test_tree_diff_and_patched_handle_chains_deeper_than_twice_recursion_limit() -> None:
    """Deep linear trees exceeding `2 * sys.getrecursionlimit()` diff and patch iteratively without `RecursionError`."""
    depth = 2 * sys.getrecursionlimit() + 50
    keys = tuple(range(depth))
    before_rows = tuple((i, Node(rows=(("v", i),), children=keys[i + 1 : i + 2])) for i in keys)
    after_rows = (*before_rows[:-1], (depth - 1, Node(rows=(("v", -1),), children=(depth,))), (depth, Node(rows=(("v", depth),))))
    before = Tree(roots=(0,), rows=before_rows)
    after = Tree(roots=(0,), rows=after_rows)

    edits = before.diff(after)
    assert _canonical(before.patched(edits)) == _canonical(after)


def test_tree_diff_and_patched_stay_bounded_and_keep_nothing(
    edited_trees: tuple[Tree[int, str, str], Tree[int, str, str], tuple[tuple[str, ...], dict[str, tuple[dict[str, int], tuple[str, ...]]]]], repeated: Callable[[Callable[[], object]], None]
) -> None:
    """Repeated `diff` and `patched` of an edited tree peak under 12 MB and keep no native or Python allocation and no object past each rebuilt tree."""
    before, after, expected = edited_trees

    def rebuild() -> None:
        assert _canonical(before.patched(before.diff(after))) == expected

    repeated(rebuild)


def test_tree_joined_and_merged_enforce_asymmetric_precedence() -> None:
    """`Tree.joined` concatenates roots in order; `Tree.merged` keeps `self` root order first while letting `other` win on shared nodes' children and shared value keys."""
    assert Tree[int, str, str].joined(()) == Tree(roots=(), rows=())

    left = Tree(roots=("a", "b"), rows=(("a", Node(rows=(("x", 1), ("keep", 10)), children=("c",))), ("b", Node()), ("c", Node())))
    right = Tree(roots=("b", "d"), rows=(("a", Node(rows=(("x", 2), ("added", 20)), children=("d",))), ("b", Node()), ("d", Node())))

    joined = Tree.joined((left, right))
    assert joined.roots == ("a", "b", "b", "d")
    assert joined.nodes["a"].children == ("d",)

    leaves = {"b": ({}, ()), "c": ({}, ()), "d": ({}, ())}
    assert _canonical(left.merged(right)) == (("a", "b", "d"), {"a": ({"x": 2, "keep": 10, "added": 20}, ("d",)), **leaves})
    assert _canonical(right.merged(left)) == (("b", "d", "a"), {"a": ({"x": 1, "keep": 10, "added": 20}, ("c",)), **leaves})


# --- [UPDATES]


@given(target=_trees(), source=_trees())
def test_updates_from_changes_only_shared_nodes_and_shared_value_names(target: Tree[int, str, str], source: Tree[int, str, str]) -> None:
    """`target.updates_from(source)` never adds or deletes nodes, children, or unshared value keys, changing solely values whose node and field name exist in both trees."""
    source_values = {key: node.values for key, node in source.rows}
    assert _canonical(target.patched(target.updates_from(source))) == (
        target.roots,
        {key: ({name: source_values.get(key, {}).get(name, value) for name, value in node.rows}, node.children) for key, node in target.rows},
    )


@given(before=_trees(), source=_trees(), user_edits=strategies.dictionaries(_KEYS, strategies.dictionaries(_FIELDS, strategies.integers(min_value=-10, max_value=10)), max_size=4))
def test_reversals_undo_untouched_applied_values_while_preserving_post_apply_user_edits(before: Tree[int, str, str], source: Tree[int, str, str], user_edits: dict[str, dict[str, int]]) -> None:
    """`current.reversals(applied)` restores prior values strictly where `current` still equals `applied.after` and leaves every post-apply user edit intact."""
    applied = before.updates_from(source)
    after = before.patched(applied)
    current = Tree(
        roots=after.roots, rows=tuple((key, Node(rows=tuple((name, user_edits.get(key, {}).get(name, value)) for name, value in node.rows), children=node.children)) for key, node in after.rows)
    )

    assert _canonical(current.patched(current.reversals(applied))) == (
        current.roots,
        {key: (dict(before.nodes[key].values) | {name: value for name, value in node.rows if value != after.nodes[key].values[name]}, node.children) for key, node in current.rows},
    )


def test_reversals_skip_deleted_nodes_and_honors_custom_equality() -> None:
    """`reversals` ignores applied edits whose node was deleted from `current` and uses the supplied `equal` predicate."""
    applied = (Changed(key="gone", before={"x": 1}, after={"x": 10}), Changed(key="kept", before={"a": 0, "b": 0}, after={"a": 10, "b": 10}))
    current = Tree(roots=("kept",), rows=(("kept", Node(rows=(("a", 11), ("b", 20)))),))
    undone = current.reversals(applied, equal=lambda left, right: abs(left - right) <= 1)
    assert undone == (Changed(key="kept", before={"a": 10}, after={"a": 0}),)
