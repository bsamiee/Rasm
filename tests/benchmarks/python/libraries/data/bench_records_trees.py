"""Tree edits at two densities, their application, and value updates with their reversals."""

from collections.abc import Mapping
from functools import partial
from itertools import filterfalse

from expression import Nothing, Some
import msgspec
import pytest

from rasm.records.trees import Node, Tree
from rasm.testing.bench import BenchmarkFixture, counted, digest_bytes, fixture_word, traced

# --- [VALUES] ---------------------------------------------------------------------------

_EDIT_DENSITY = pytest.mark.parametrize("edited", [100, 4], ids=lambda stride: f"edited={1 / stride:.0%}")

# --- [OPERATIONS] -----------------------------------------------------------------------


def canonical(tree: Tree[int, str, str], /) -> tuple[tuple[str, ...], dict[str, tuple[dict[str, int], tuple[str, ...]]]]:
    """Returns a tree's roots and each node's values and children, free of row order."""
    return tree.roots, {key: (dict(node.rows), node.children) for key, node in tree.rows}


def digest(value: object, /) -> str:
    """Returns the digest of a deterministic encoding of edits or a canonical tree, each edit named by its kind."""
    return digest_bytes(msgspec.json.encode(value, order="deterministic", enc_hook=_builtin))


def _builtin(value: object, /) -> object:
    """Encodes an edit's optional parent and read-only value mappings."""
    match value:
        case Some() | Nothing():
            return value.to_optional()
        case Mapping():
            return dict(value)
        case _:
            raise NotImplementedError(type(value))


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(params=(100, 10_000), ids=lambda count: f"nodes={count}")
def node_tree(request: pytest.FixtureRequest) -> Tree[int, str, str]:
    """Builds the shared breadth-first topology with four values and up to four children per node."""
    keys = tuple(f"n{index:05d}" for index in range(request.param))
    seed = 137
    return Tree(
        roots=keys[:1],
        rows=tuple(
            (
                key,
                Node(
                    rows=(
                        ("x", fixture_word(seed, index * 3) % 20_001 - 10_000),
                        ("y", fixture_word(seed, index * 3 + 1) % 20_001 - 10_000),
                        ("z", fixture_word(seed, index * 3 + 2) % 4096),
                        ("rank", index),
                    ),
                    children=keys[index * 4 + 1 : index * 4 + 5],
                ),
            )
            for index, key in enumerate(keys)
        ),
    )


def _edited_tree(before: Tree[int, str, str], /, *, stride: int) -> Tree[int, str, str]:
    """Edits node values and sibling order at `stride`, removes every `stride * 5`th leaf, and inserts a child every `stride * 4` nodes."""
    leaves = tuple(key for key, node in before.rows if not node.children)
    deleted = frozenset(leaves[:: stride * 5])
    interval = stride * 4
    inserted = {key: (f"ins{slot * interval:05d}",) for slot, (key, _) in enumerate(before.rows[::interval]) if key not in deleted}

    def edited(index: int, key: str, node: Node[int, str, str], /) -> Node[int, str, str]:
        children = tuple(filterfalse(deleted.__contains__, node.children))
        if index % stride == 0:
            name, value = node.rows[0]
            return Node(rows=((name, value + index % 7 + 1), *node.rows[1:]), children=children[-1:] + children[:-1] + inserted.get(key, ()))
        return Node(rows=node.rows, children=children)

    return Tree(
        roots=tuple(filterfalse(deleted.__contains__, before.roots)),
        rows=(
            *((key, edited(index, key, node)) for index, (key, node) in enumerate(before.rows) if key not in deleted),
            *((key, Node(rows=(("x", fixture_word(139, index) % 500 + 1), ("y", 0), ("z", 1), ("rank", -1)))) for index, (key,) in enumerate(inserted.values())),
        ),
    )


# --- [BENCHMARKS] -----------------------------------------------------------------------


@_EDIT_DENSITY
def test_tree_diff(benchmark: BenchmarkFixture, node_tree: Tree[int, str, str], edited: int) -> None:
    """`diff` of a tree against its edit: deletions, value changes, reordered siblings, and inserted children."""
    after = _edited_tree(node_tree, stride=edited)
    drawn = partial(node_tree.diff, after)
    edits = benchmark(drawn)
    assert canonical(node_tree.patched(edits)) == canonical(after)
    benchmark.extra_info |= {"digest": digest(tuple((type(edit).__name__, edit) for edit in edits)), **counted(drawn, calls=16), **traced(drawn)}


@_EDIT_DENSITY
def test_tree_patched(benchmark: BenchmarkFixture, node_tree: Tree[int, str, str], edited: int) -> None:
    """`patched` with the edits `diff` draws, which rebuilds the edited tree."""
    after = _edited_tree(node_tree, stride=edited)
    applied = partial(node_tree.patched, node_tree.diff(after))
    merged = benchmark(applied)
    assert canonical(merged) == canonical(after)
    benchmark.extra_info |= {"digest": digest(canonical(merged)), **counted(applied, calls=16), **traced(applied)}


def test_tree_updates_from(benchmark: BenchmarkFixture, node_tree: Tree[int, str, str]) -> None:
    """`updates_from` a source tree over the nodes and names both hold."""
    source = _edited_tree(node_tree, stride=3)
    updating = partial(node_tree.updates_from, source)
    applied = benchmark(updating)
    incoming = {key: dict(node.rows) for key, node in source.rows}
    expected = {key: ({name: incoming.get(key, {}).get(name, value) for name, value in node.rows}, node.children) for key, node in node_tree.rows}
    assert canonical(node_tree.patched(applied)) == (node_tree.roots, expected)
    benchmark.extra_info |= {"digest": digest(applied), **counted(updating, calls=16), **traced(updating)}


def test_tree_reversals(benchmark: BenchmarkFixture, node_tree: Tree[int, str, str]) -> None:
    """`reversals` of value updates, which restore the target tree."""
    target = node_tree
    applied = target.updates_from(_edited_tree(target, stride=3))
    updated = target.patched(applied)
    reverted = partial(updated.reversals, applied)
    undone = benchmark(reverted)
    assert canonical(updated) != canonical(target)
    assert canonical(updated.patched(undone)) == canonical(target)
    benchmark.extra_info |= {"digest": digest(undone), **counted(reverted, calls=16), **traced(reverted)}
