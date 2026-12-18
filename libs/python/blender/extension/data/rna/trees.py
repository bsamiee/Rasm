"""Keyed owner trees with pre-indexed immutable mappings, structural edits, and graph reachability."""

from collections import defaultdict, deque
from collections.abc import Callable, Collection, Hashable, Iterable, Mapping
from difflib import SequenceMatcher
from functools import cached_property, reduce
from itertools import chain, groupby
from operator import eq
from types import MappingProxyType
from typing import final, Self

from expression import NOTHING, Option, Some
from expression.collections import Block, seq
import msgspec

# --- [TYPES] ----------------------------------------------------------------------------

type Edit[V, K: Hashable, N: Hashable] = Inserted[V, K, N] | Deleted[V, K, N] | Moved[K] | Reparametrized[V, K, N]

# --- [MODELS] ---------------------------------------------------------------------------


class Owner[V, K: Hashable, N: Hashable](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Owner value rows, any hashable name a JSON array encodes, with ordered child keys and a cached immutable value index."""

    rows: tuple[tuple[N, V], ...] = ()
    children: tuple[K, ...] = ()

    def __post_init__(self) -> None:
        """Builds the immutable value mapping once at construction."""
        _ = self.values

    @cached_property
    def values(self) -> Mapping[N, V]:
        """Immutable values by name, computed once at construction."""
        return MappingProxyType(dict(self.rows))


class Place[K: Hashable](msgspec.Struct, frozen=True, kw_only=True):
    """Sibling index under parent or among roots."""

    parent: Option[K]
    index: int


class Tree[V, K: Hashable, N: Hashable](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Owners by stable key, ordered under parents with a cached immutable owner index."""

    roots: tuple[K, ...]
    rows: tuple[tuple[K, Owner[V, K, N]], ...]

    def __post_init__(self) -> None:
        """Builds the immutable owner mapping once at construction."""
        _ = self.owners

    @cached_property
    def owners(self) -> Mapping[K, Owner[V, K, N]]:
        """Immutable owners by key, computed once at construction."""
        return MappingProxyType(dict(self.rows))

    @classmethod
    def joined(cls, trees: Collection[Self]) -> Self:
        """Concatenates trees in order."""
        return cls(roots=tuple(key for tree in trees for key in tree.roots), rows=tuple(dict(row for tree in trees for row in tree.rows).items()))

    def merged(self, other: Self) -> Self:
        """Returns owners of both trees, an owner both hold taking other's children and other's values over this tree's.

        Args:
            other: Tree whose owners and values win.

        Returns:
            Tree with this tree's roots, then other's roots it lacks.
        """
        held = self.owners
        entering = {key: msgspec.structs.replace(owner, rows=tuple(dict(chain(held[key].rows, owner.rows)).items())) if key in held else owner for key, owner in other.rows}
        return type(self)(roots=tuple(dict.fromkeys((*self.roots, *other.roots))), rows=tuple({**held, **entering}.items()))

    def places(self) -> dict[K, Place[K]]:
        """Returns place per owner."""
        return {
            key: Place(parent=parent, index=index)
            for parent, children in chain(((NOTHING, self.roots),), ((Some(key), owner.children) for key, owner in self.owners.items()))
            for index, key in enumerate(children)
        }


class _Placed[V, K: Hashable, N: Hashable](msgspec.Struct, frozen=True, kw_only=True):
    """Owner with value rows at place."""

    key: K
    place: Place[K]
    rows: tuple[tuple[N, V], ...] = ()


@final
class Inserted[V, K: Hashable, N: Hashable](_Placed[V, K, N], frozen=True, kw_only=True):
    """Owner entering tree at place."""


@final
class Deleted[V, K: Hashable, N: Hashable](_Placed[V, K, N], frozen=True, kw_only=True):
    """Owner leaving tree from place."""


@final
class Moved[K: Hashable](msgspec.Struct, frozen=True, kw_only=True):
    """Owner changing parent or sibling position from before to place."""

    key: K
    before: Place[K]
    place: Place[K]


@final
class Reparametrized[V, K: Hashable, N: Hashable](msgspec.Struct, frozen=True, kw_only=True):
    """Owner values by name, changed or removed ones as before, and changed or added ones as after."""

    key: K
    before: Mapping[N, V]
    after: Mapping[N, V]

    @classmethod
    def of(cls, key: K, before: Mapping[N, V], after: Mapping[N, V], *, equal: Callable[[V, V], bool] = eq) -> Option[Self]:
        """Returns changed, removed, and added values."""
        kept = frozenset(name for name, value in before.items() if name in after and equal(after[name], value))
        prior, later = ({name: value for name, value in held.items() if name not in kept} for held in (before, after))
        return Some(cls(key=key, before=MappingProxyType(prior), after=MappingProxyType(later))) if prior or later else NOTHING


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [TREES]


def diff[V, K: Hashable, N: Hashable](before: Tree[V, K, N], after: Tree[V, K, N], *, equal: Callable[[V, V], bool] = eq) -> tuple[Edit[V, K, N], ...]:
    """Returns deletions, value changes, and target-ordered moves and insertions."""
    was, now = before.places(), after.places()
    old, new = before.owners, after.owners
    kept = frozenset(
        key
        for _, siblings in groupby((key for key, place in now.items() if key in was and was[key].parent == place.parent), key=lambda key: now[key].parent)
        for target in (tuple(siblings),)
        for _, start, size in SequenceMatcher(None, sorted(target, key=lambda key: was[key].index), target, autojunk=False).get_matching_blocks()
        for key in target[start : start + size]
    )
    return (
        *(Deleted(key=key, place=was[key], rows=owner.rows) for key, owner in old.items() if key not in new),
        *(edit for key, owner in new.items() if key in old for edit in Reparametrized[V, K, N].of(key, old[key].values, owner.values, equal=equal).to_list()),
        *(Moved(key=key, before=was[key], place=place) if key in was else Inserted(key=key, place=place, rows=new[key].rows) for key, place in now.items() if key not in kept),
    )


def merge[V, K: Hashable, N: Hashable](state: Tree[V, K, N], edits: Iterable[Edit[V, K, N]]) -> Tree[V, K, N]:
    """Applies edits drawn against state, value changes of one owner in edit order and entering owners by target index."""
    held = tuple(edits)
    gone = frozenset(edit.key for edit in held if isinstance(edit, Deleted))
    lifted = gone.union(edit.key for edit in held if isinstance(edit, Moved))
    rows: dict[K, tuple[tuple[N, V], ...]] = dict(chain(((key, owner.rows) for key, owner in state.rows if key not in gone), ((edit.key, edit.rows) for edit in held if isinstance(edit, Inserted))))
    positions = {key: index for index, key in enumerate(rows)}
    changed: list[Reparametrized[V, K, N]] = sorted((edit for edit in held if isinstance(edit, Reparametrized) and edit.key in rows), key=lambda edit: positions[edit.key])

    def applied(values: tuple[tuple[N, V], ...], edit: Reparametrized[V, K, N], /) -> tuple[tuple[N, V], ...]:
        return tuple({**{name: value for name, value in values if name not in edit.before}, **edit.after}.items())

    rows.update((key, reduce(applied, changes, rows[key])) for key, changes in groupby(changed, key=lambda edit: edit.key))
    parents: Iterable[tuple[Option[K], tuple[K, ...]]] = chain(((NOTHING, state.roots),), ((Some(key), owner.children) for key, owner in state.rows))
    order: defaultdict[Option[K], deque[K]] = defaultdict(deque, {parent: deque(key for key in children if key not in lifted) for parent, children in parents})
    entering: list[Inserted[V, K, N] | Moved[K]] = sorted((edit for edit in held if isinstance(edit, Inserted | Moved)), key=lambda edit: edit.place.index)
    seq.iter(lambda edit: order[edit.place.parent].insert(edit.place.index, edit.key))(entering)
    return Tree(roots=tuple(order[NOTHING]), rows=tuple((key, Owner(rows=values, children=tuple(order.get(Some(key), ())))) for key, values in rows.items()))


def transfer[V, K: Hashable, N: Hashable](target: Tree[V, K, N], source: Tree[V, K, N], *, equal: Callable[[V, V], bool] = eq) -> tuple[Reparametrized[V, K, N], ...]:
    """Returns source values for owners and names both share."""
    held = target.owners
    return tuple(
        edit
        for key, owner in source.owners.items()
        if key in held
        for old, new in ((held[key].values, owner.values),)
        for edit in Reparametrized[V, K, N].of(key, {name: value for name, value in old.items() if name in new}, {name: value for name, value in new.items() if name in old}, equal=equal).to_list()
    )


def revert[V, K: Hashable, N: Hashable](current: Tree[V, K, N], applied: Iterable[Reparametrized[V, K, N]], *, equal: Callable[[V, V], bool] = eq) -> tuple[Reparametrized[V, K, N], ...]:
    """Returns prior values where current matches applied."""
    owners = current.owners
    return tuple(
        undone
        for edit in applied
        if edit.key in owners
        for values in (owners[edit.key].values,)
        for kept in ({name: value for name, value in edit.after.items() if name in edit.before and name in values and equal(values[name], value)},)
        for undone in Reparametrized[V, K, N].of(edit.key, kept, {name: value for name, value in edit.before.items() if name in kept}, equal=equal).to_list()
    )


# --- [WALKS]


def reached[T: Hashable](seeds: Iterable[T], children: Callable[[T], Iterable[T]], /) -> Block[T]:
    """Returns seeds and every node children reach from them, depth first in child order, each node once at its first reach."""
    seen, pending = set[T](), [None, iter(seeds)]

    def descend() -> tuple[T] | None:
        match next(((nodes, node) for nodes in iter(pending.pop, None) for node in nodes if node not in seen), None):
            case (nodes, node):
                seen.add(node)
                pending.extend((nodes, iter(children(node))))
                return (node,)
            case None:
                return None

    return Block(node for (node,) in iter(descend, None))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Deleted", "Edit", "Inserted", "Moved", "Owner", "Place", "Reparametrized", "Tree", "diff", "merge", "reached", "revert", "transfer"]
