"""`rasm.records` keyed owner trees: diff against an edit, merge of those edits, value transfer and its revert, and reachability over graphs sharing children."""

from collections.abc import Hashable, Mapping
from functools import partial

from expression import Nothing, Some
import msgspec
import pytest

from rasm.records.trees import diff, merge, Owner, reached, revert, transfer, Tree
from rasm.testing.bench import BenchmarkFixture, counted, digest_bytes, fixture_word, traced

# --- [CONSTANTS] ------------------------------------------------------------------------

_SHAPES = (pytest.param(1, id="shape=chain"), pytest.param(4, id="shape=lattice"))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _owner_tree(owners: int, /, *, seed: int = 137) -> Tree[int, str, str]:
    """Returns a keyed tree of `owners` owners, each holding four seeded values and up to four children in breadth-first key order."""
    return Tree(
        roots=("n00000",) if owners else (),
        rows=tuple(
            (
                f"n{index:05d}",
                Owner(
                    rows=(
                        ("x", fixture_word(seed, index * 3) % 20_001 - 10_000),
                        ("y", fixture_word(seed, index * 3 + 1) % 20_001 - 10_000),
                        ("z", fixture_word(seed, index * 3 + 2) % 4096),
                        ("rank", index),
                    ),
                    children=tuple(f"n{child:05d}" for child in range(index * 4 + 1, min(owners, (index + 1) * 4 + 1))),
                ),
            )
            for index in range(owners)
        ),
    )


def _edited_tree(before: Tree[int, str, str], /, *, share: float, seed: int = 139) -> Tree[int, str, str]:
    """Returns the tree with a `share` of its owners changed in value and sibling order, a fifth of that share's leaves deleted, and a quarter of it gaining an inserted child."""
    step = max(1, round(1.0 / share))
    deleted = frozenset(key for key, owner in before.rows[step :: step * 5] if not owner.children)
    kept = tuple((index, key, owner) for index, (key, owner) in enumerate(before.rows) if key not in deleted)

    def edited(index: int, owner: Owner[int, str, str], /) -> Owner[int, str, str]:
        changes = index % step == 0
        children = tuple(child for child in owner.children if child not in deleted)
        ordered = (*children[-1:], *children[:-1]) if changes else children
        values = tuple((name, value + index % 7 + 1 if name == "x" and changes else value) for name, value in owner.rows)
        return Owner(rows=values, children=(*ordered, *((f"ins{index:05d}",) if index % (step * 4) == 0 else ())))

    return Tree(
        roots=tuple(root for root in before.roots if root not in deleted),
        rows=tuple(
            *group
            for group in (
                ((key, edited(index, owner)) for index, key, owner in kept),
                (
                    (f"ins{index:05d}", Owner(rows=(("x", fixture_word(seed, slot) % 500 + 1), ("y", 0), ("z", 1), ("rank", -1))))
                    for slot, index in enumerate(index for index, _, _ in kept if index % (step * 4) == 0)
                ),
            )
        ),
    )


def canonical[V, K: Hashable, N: Hashable](tree: Tree[V, K, N], /) -> tuple[tuple[K, ...], dict[K, tuple[dict[N, V], tuple[K, ...]]]]:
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


# --- [COMPOSITION] ----------------------------------------------------------------------


@pytest.fixture(params=(100, 10_000), ids=lambda count: f"owners={count}")
def owner_tree(request: pytest.FixtureRequest) -> Tree[int, str, str]:
    """Supply the same baseline topology for each tree operation at a given size."""
    return _owner_tree(int(request.param))


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("edited", [0.01, 0.25], ids=lambda share: f"edited={share:.0%}")
def test_tree_diff(benchmark: BenchmarkFixture, owner_tree: Tree[int, str, str], edited: float) -> None:
    """`diff` of an owner tree against its edit: deletions, value changes, reordered siblings, and inserted children."""
    before, after = owner_tree, _edited_tree(owner_tree, share=edited)
    drawn = partial(diff, before, after)
    edits = benchmark(drawn)
    assert canonical(merge(before, edits)) == canonical(after)
    benchmark.extra_info |= {"digest": digest(tuple((type(edit).__name__, edit) for edit in edits)), **counted(drawn, calls=16), **traced(drawn)}


@pytest.mark.parametrize("edited", [0.01, 0.25], ids=lambda share: f"edited={share:.0%}")
def test_tree_merge(benchmark: BenchmarkFixture, owner_tree: Tree[int, str, str], edited: float) -> None:
    """`merge` of the edits `diff` draws, which rebuilds the edited tree."""
    before, after = owner_tree, _edited_tree(owner_tree, share=edited)
    applied = partial(merge, before, diff(before, after))
    merged = benchmark(applied)
    assert canonical(merged) == canonical(after)
    benchmark.extra_info |= {"digest": digest(canonical(merged)), **counted(applied, calls=16), **traced(applied)}


def test_tree_transfer(benchmark: BenchmarkFixture, owner_tree: Tree[int, str, str]) -> None:
    """`transfer` of a source tree's values onto the owners and names a target shares with it."""
    target, source = owner_tree, _edited_tree(owner_tree, share=0.30)
    shared = source.owners
    transferred = partial(transfer, target, source)
    applied = benchmark(transferred)
    assert canonical(merge(target, applied)) == (
        target.roots,
        {key: (dict(owner.rows) | {name: value for name, value in shared.get(key, Owner()).rows if name in owner.values}, owner.children) for key, owner in target.rows},
    )
    benchmark.extra_info |= {"digest": digest(applied), **counted(transferred, calls=16), **traced(transferred)}


def test_tree_revert(benchmark: BenchmarkFixture, owner_tree: Tree[int, str, str]) -> None:
    """`revert` of a transfer, whose merge restores the target tree."""
    target = owner_tree
    applied = transfer(target, _edited_tree(target, share=0.30))
    updated = merge(target, applied)
    reverted = partial(revert, updated, applied)
    undone = benchmark(reverted)
    assert canonical(updated) != canonical(target)
    assert canonical(merge(updated, undone)) == canonical(target)
    benchmark.extra_info |= {"digest": digest(undone), **counted(reverted, calls=16), **traced(reverted)}


@pytest.mark.parametrize("nodes", [1000, 100_000], ids=lambda nodes: f"nodes={nodes}")
@pytest.mark.parametrize("fanout", _SHAPES)
def test_reached(benchmark: BenchmarkFixture, nodes: int, fanout: int) -> None:
    """`reached` over a chain and over a lattice whose nodes each link their next four, every later node reached again from up to three others, each node once in depth-first child order."""
    links = {node: tuple(range(node + 1, min(nodes, node + 1 + fanout))) for node in range(nodes)}
    walked = partial(reached, (0,), links.__getitem__)
    visited = benchmark(walked)
    assert tuple(visited) == tuple(range(nodes))
    benchmark.extra_info |= {"digest": digest(tuple(visited)), **counted(walked, calls=16), **traced(walked)}
