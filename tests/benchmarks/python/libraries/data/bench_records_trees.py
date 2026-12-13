"""`rasm.records` keyed owner trees: diff against an edit, merge of those edits, value transfer and its revert, and reachability over graphs sharing children."""

from collections.abc import Hashable, Mapping
from functools import partial

from expression import Nothing, Some
import msgspec
import pytest

from rasm.records import diff, merge, Owner, reached, revert, transfer, Tree
from rasm.testing.bench import BenchmarkFixture, counted, digest_bytes, fixture_cache_filter, fixture_word, traced

# --- [CONSTANTS] ------------------------------------------------------------------------

_OWNERS = (pytest.param(100, id="owners=100"), pytest.param(10_000, id="owners=10000"))
_EDITED = (pytest.param(0.01, id="edited=1%"), pytest.param(0.25, id="edited=25%"))
_NODES = (pytest.param(1000, id="nodes=1000"), pytest.param(100_000, id="nodes=100000"))
_SHAPES = (pytest.param(1, id="shape=chain"), pytest.param(4, id="shape=lattice"))
_MEMORY = (
    pytest.param(50, id="peak", marks=pytest.mark.limit_memory("12 MB")),
    pytest.param(50, id="leaks", marks=pytest.mark.limit_leaks("0 B", filter_fn=fixture_cache_filter())),
    pytest.param(50, id="objects", marks=pytest.mark.limit_leaked_objects()),
)

# --- [OPERATIONS] -----------------------------------------------------------------------


def owner_tree(owners: int, /, *, seed: int) -> Tree[int, str, str]:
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


def edited_tree(before: Tree[int, str, str], /, *, share: float, seed: int) -> Tree[int, str, str]:
    """Returns the tree with a `share` of its owners changed in value and sibling order, a fifth of that share's leaves deleted, and a quarter of it gaining an inserted child."""
    step = max(1, round(1.0 / share))
    owners = before.owners
    deleted = frozenset(key for key in (f"n{index:05d}" for index in range(step, len(before.rows), step * 5)) if not owners[key].children)
    kept = tuple((index, key, owner) for index, (key, owner) in enumerate(before.rows) if key not in deleted)

    def edited(index: int, owner: Owner[int, str, str], /) -> Owner[int, str, str]:
        children = tuple(child for child in owner.children if child not in deleted)
        ordered = (children[-1], *children[:-1]) if len(children) >= 2 and index % step == 0 else children
        values = tuple((name, value + index % 7 + 1 if name == "x" and index % step == 0 else value) for name, value in owner.rows)
        return Owner(rows=values, children=(*ordered, *((f"ins{index:05d}",) if index % (step * 4) == 0 else ())))

    return Tree(
        roots=tuple(root for root in before.roots if root not in deleted),
        rows=(
            *((key, edited(index, owner)) for index, key, owner in kept),
            *(
                (f"ins{index:05d}", Owner(rows=(("x", fixture_word(seed, slot) % 500 + 1), ("y", 0), ("z", 1), ("rank", -1))))
                for slot, index in enumerate(index for index, _, _ in kept if index % (step * 4) == 0)
            ),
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


@pytest.fixture
def owner_pair() -> tuple[Tree[int, str, str], Tree[int, str, str]]:
    """Returns a 1,000-owner tree and its 25% edit, diffed once so every codec and type cache is warm before memray traces."""
    before = owner_tree(1000, seed=137)
    after = edited_tree(before, share=0.25, seed=139)
    merge(before, diff(before, after))
    return before, after


# --- [BENCHMARKS] -----------------------------------------------------------------------

# --- [TIMING]


@pytest.mark.parametrize("owners", _OWNERS)
@pytest.mark.parametrize("edited", _EDITED)
def test_tree_diff(benchmark: BenchmarkFixture, owners: int, edited: float) -> None:
    """`diff` of an owner tree against its edit: deletions, value changes, reordered siblings, and inserted children."""
    before = owner_tree(owners, seed=137)
    after = edited_tree(before, share=edited, seed=139)
    drawn = partial(diff, before, after)
    edits = benchmark(drawn)
    assert canonical(merge(before, edits)) == canonical(after)
    benchmark.extra_info |= {"digest": digest(tuple((type(edit).__name__, edit) for edit in edits)), **counted(drawn, calls=16), **traced(drawn)}


@pytest.mark.parametrize("owners", _OWNERS)
@pytest.mark.parametrize("edited", _EDITED)
def test_tree_merge(benchmark: BenchmarkFixture, owners: int, edited: float) -> None:
    """`merge` of the edits `diff` draws, which rebuilds the edited tree."""
    before = owner_tree(owners, seed=137)
    after = edited_tree(before, share=edited, seed=139)
    applied = partial(merge, before, diff(before, after))
    merged = benchmark(applied)
    assert canonical(merged) == canonical(after)
    benchmark.extra_info |= {"digest": digest(canonical(merged)), **counted(applied, calls=16), **traced(applied)}


@pytest.mark.parametrize("owners", _OWNERS)
def test_tree_transfer(benchmark: BenchmarkFixture, owners: int) -> None:
    """`transfer` of a source tree's values onto the owners and names a target shares with it."""
    target = owner_tree(owners, seed=137)
    source = edited_tree(target, share=0.30, seed=139)
    shared = source.owners
    transferred = partial(transfer, target, source)
    applied = benchmark(transferred)
    assert canonical(merge(target, applied)) == (
        target.roots,
        {key: (dict(owner.rows) | {name: value for name, value in shared.get(key, Owner()).rows if name in owner.values}, owner.children) for key, owner in target.rows},
    )
    benchmark.extra_info |= {"digest": digest(applied), **counted(transferred, calls=16), **traced(transferred)}


@pytest.mark.parametrize("owners", _OWNERS)
def test_tree_revert(benchmark: BenchmarkFixture, owners: int) -> None:
    """`revert` of a transfer, whose merge restores the target tree."""
    target = owner_tree(owners, seed=137)
    applied = transfer(target, edited_tree(target, share=0.30, seed=139))
    updated = merge(target, applied)
    reverted = partial(revert, updated, applied)
    undone = benchmark(reverted)
    assert canonical(updated) != canonical(target)
    assert canonical(merge(updated, undone)) == canonical(target)
    benchmark.extra_info |= {"digest": digest(undone), **counted(reverted, calls=16), **traced(reverted)}


@pytest.mark.parametrize("nodes", _NODES)
@pytest.mark.parametrize("fanout", _SHAPES)
def test_reached(benchmark: BenchmarkFixture, nodes: int, fanout: int) -> None:
    """`reached` over a chain and over a lattice whose nodes each link their next four, every later node reached again from up to three others, each node once in depth-first child order."""
    links = {node: tuple(range(node + 1, min(nodes, node + 1 + fanout))) for node in range(nodes)}
    walked = partial(reached, (0,), links.__getitem__)
    visited = benchmark(walked)
    assert tuple(visited) == tuple(range(nodes))
    benchmark.extra_info |= {"digest": digest(tuple(visited)), **counted(walked, calls=16), **traced(walked)}


# --- [MEMORY]


@pytest.mark.parametrize("repeats", _MEMORY)
def test_tree_diff_memory(owner_pair: tuple[Tree[int, str, str], Tree[int, str, str]], repeats: int) -> None:
    """Bounds the peak of repeated diff and merge cycles, and refuses native or Python allocations and objects they keep."""
    before, after = owner_pair
    expected = canonical(after)
    assert all(canonical(merge(before, diff(before, after))) == expected for _ in range(repeats))
