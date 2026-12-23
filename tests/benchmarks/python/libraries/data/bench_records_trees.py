"""`rasm.records` keyed owner trees: diff against an edit, merge of those edits, value transfer and its revert, and reachability over graphs sharing children."""

from collections.abc import Mapping
from functools import partial
from itertools import filterfalse

from expression import Nothing, Some
import msgspec
import pytest

from rasm.records.trees import diff, merge, Owner, reached, revert, transfer, Tree
from rasm.testing.bench import BenchmarkFixture, counted, digest_bytes, fixture_word, traced

# --- [VALUES] ---------------------------------------------------------------------------

_EDIT_DENSITY = pytest.mark.parametrize("edited", [100, 4], ids=lambda stride: f"edited={1 / stride:.0%}")

# --- [OPERATIONS] -----------------------------------------------------------------------


def canonical(tree: Tree[int, str, str], /) -> tuple[tuple[str, ...], dict[str, tuple[dict[str, int], tuple[str, ...]]]]:
    """Returns a tree's roots and each owner's values and children, free of row order."""
    return tree.roots, {key: (dict(owner.rows), owner.children) for key, owner in tree.rows}


def _builtin(value: object, /) -> object:
    """Encodes an edit's optional parent and read-only value mappings."""
    match value:
        case Some() | Nothing():
            return value.to_optional()
        case Mapping():
            return dict(value)
        case _:
            raise NotImplementedError(type(value))


def digest(value: object, /) -> str:
    """Returns the digest of a deterministic encoding of edits or a canonical tree, each edit named by its kind."""
    return digest_bytes(msgspec.json.encode(value, order="deterministic", enc_hook=_builtin))


# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(params=(100, 10_000), ids=lambda count: f"owners={count}")
def owner_tree(request: pytest.FixtureRequest) -> Tree[int, str, str]:
    """Builds the shared breadth-first topology with four values and up to four children per owner."""
    keys = tuple(f"n{index:05d}" for index in range(request.param))
    seed = 137
    return Tree(
        roots=keys[:1],
        rows=tuple(
            (
                key,
                Owner(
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
    """Edits owner values and sibling order at `stride`, removes every `stride * 5`th leaf, and inserts a child every `stride * 4` owners."""
    leaves = tuple(key for key, owner in before.rows if not owner.children)
    deleted = frozenset(leaves[:: stride * 5])
    interval = stride * 4
    inserted = {key: (f"ins{slot * interval:05d}",) for slot, (key, _) in enumerate(before.rows[::interval]) if key not in deleted}

    def edited(index: int, key: str, owner: Owner[int, str, str], /) -> Owner[int, str, str]:
        children = tuple(filterfalse(deleted.__contains__, owner.children))
        if index % stride == 0:
            name, value = owner.rows[0]
            return Owner(rows=((name, value + index % 7 + 1), *owner.rows[1:]), children=children[-1:] + children[:-1] + inserted.get(key, ()))
        return Owner(rows=owner.rows, children=children)

    return Tree(
        roots=tuple(filterfalse(deleted.__contains__, before.roots)),
        rows=(
            *((key, edited(index, key, owner)) for index, (key, owner) in enumerate(before.rows) if key not in deleted),
            *((key, Owner(rows=(("x", fixture_word(139, index) % 500 + 1), ("y", 0), ("z", 1), ("rank", -1)))) for index, (key,) in enumerate(inserted.values())),
        ),
    )


# --- [BENCHMARKS] -----------------------------------------------------------------------


@_EDIT_DENSITY
def test_tree_diff(benchmark: BenchmarkFixture, owner_tree: Tree[int, str, str], edited: int) -> None:
    """`diff` of an owner tree against its edit: deletions, value changes, reordered siblings, and inserted children."""
    after = _edited_tree(owner_tree, stride=edited)
    drawn = partial(diff, owner_tree, after)
    edits = benchmark(drawn)
    assert canonical(merge(owner_tree, edits)) == canonical(after)
    benchmark.extra_info |= {"digest": digest(tuple((type(edit).__name__, edit) for edit in edits)), **counted(drawn, calls=16), **traced(drawn)}


@_EDIT_DENSITY
def test_tree_merge(benchmark: BenchmarkFixture, owner_tree: Tree[int, str, str], edited: int) -> None:
    """`merge` of the edits `diff` draws, which rebuilds the edited tree."""
    after = _edited_tree(owner_tree, stride=edited)
    applied = partial(merge, owner_tree, diff(owner_tree, after))
    merged = benchmark(applied)
    assert canonical(merged) == canonical(after)
    benchmark.extra_info |= {"digest": digest(canonical(merged)), **counted(applied, calls=16), **traced(applied)}


def test_tree_transfer(benchmark: BenchmarkFixture, owner_tree: Tree[int, str, str]) -> None:
    """`transfer` of a source tree's values onto the owners and names a target shares with it."""
    source = _edited_tree(owner_tree, stride=3)
    transferred = partial(transfer, owner_tree, source)
    applied = benchmark(transferred)
    incoming = {key: dict(owner.rows) for key, owner in source.rows}
    expected = {key: ({name: incoming.get(key, {}).get(name, value) for name, value in owner.rows}, owner.children) for key, owner in owner_tree.rows}
    assert canonical(merge(owner_tree, applied)) == (owner_tree.roots, expected)
    benchmark.extra_info |= {"digest": digest(applied), **counted(transferred, calls=16), **traced(transferred)}


def test_tree_revert(benchmark: BenchmarkFixture, owner_tree: Tree[int, str, str]) -> None:
    """`revert` of a transfer, whose merge restores the target tree."""
    target = owner_tree
    applied = transfer(target, _edited_tree(target, stride=3))
    updated = merge(target, applied)
    reverted = partial(revert, updated, applied)
    undone = benchmark(reverted)
    assert canonical(updated) != canonical(target)
    assert canonical(merge(updated, undone)) == canonical(target)
    benchmark.extra_info |= {"digest": digest(undone), **counted(reverted, calls=16), **traced(reverted)}


@pytest.mark.parametrize("nodes", [1000, 100_000], ids=lambda nodes: f"nodes={nodes}")
@pytest.mark.parametrize("fanout", [pytest.param(1, id="shape=chain"), pytest.param(4, id="shape=lattice")])
def test_reached(benchmark: BenchmarkFixture, nodes: int, fanout: int) -> None:
    """Walks the chain and lattice in child order, following the longest edge before visiting shorter branches."""
    links = {node: tuple(range(min(nodes - 1, node + fanout), node, -1)) for node in range(nodes)}
    walked = partial(reached, (0,), links.__getitem__)
    visited = tuple(benchmark(walked))
    spine = range(0, nodes, fanout)
    branches = (child for node in reversed(spine) for child in range(min(nodes - 1, node + fanout - 1), node, -1))
    assert visited == (*spine, *branches)
    benchmark.extra_info |= {"digest": digest(visited), **counted(walked, calls=16), **traced(walked)}
