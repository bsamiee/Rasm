"""Keyed owner trees with their edits, and walks reaching each node once."""

from collections.abc import Callable, Collection, Hashable, Iterable, Mapping
from difflib import SequenceMatcher
from itertools import chain, groupby
from operator import eq
from types import MappingProxyType
from typing import Self

from expression import NOTHING, Option, Some
from expression.collections import Block
import msgspec

# --- [TYPES] ----------------------------------------------------------------------------

type Edit[V, K: Hashable, N: Hashable] = Inserted[V, K, N] | Deleted[V, K, N] | Moved[K] | Reparametrized[V, K, N]

# --- [MODELS] ---------------------------------------------------------------------------


class Owner[V, K: Hashable, N: Hashable](msgspec.Struct, frozen=True, kw_only=True):
    """Owner value rows, any hashable name a JSON array encodes, with ordered child keys."""

    rows: tuple[tuple[N, V], ...] = ()
    children: tuple[K, ...] = ()

    @property
    def values(self) -> Mapping[N, V]:
        """Values by name."""
        return MappingProxyType(dict(self.rows))


class Place[K: Hashable](msgspec.Struct, frozen=True, kw_only=True):
    """Sibling index under parent or among roots."""

    parent: Option[K]
    index: int


class Tree[V, K: Hashable, N: Hashable](msgspec.Struct, frozen=True, kw_only=True):
    """Owners by stable key, ordered under parents."""

    roots: tuple[K, ...]
    rows: tuple[tuple[K, Owner[V, K, N]], ...]

    @property
    def owners(self) -> Mapping[K, Owner[V, K, N]]:
        """Owners by key."""
        return MappingProxyType(dict(self.rows))

    @classmethod
    def joined(cls, trees: Collection[Self]) -> Self:
        """Concatenates trees in order."""
        return cls(roots=tuple(key for tree in trees for key in tree.roots), rows=tuple({key: owner for tree in trees for key, owner in tree.rows}.items()))

    def merged(self, other: Self) -> Self:
        """Returns owners of both trees, an owner both hold taking other's children and other's values over this tree's.

        Args:
            other: Tree whose owners and values win.

        Returns:
            Tree with this tree's roots, then other's roots it lacks.
        """
        held, entering = self.owners, other.owners
        shared = {key: msgspec.structs.replace(entering[key], rows=tuple(dict(chain(held[key].rows, entering[key].rows)).items())) for key in held.keys() & entering.keys()}
        return type(self)(roots=tuple(dict.fromkeys((*self.roots, *other.roots))), rows=tuple({**held, **entering, **shared}.items()))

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


class Inserted[V, K: Hashable, N: Hashable](_Placed[V, K, N], frozen=True, kw_only=True):
    """Owner entering tree at place."""


class Deleted[V, K: Hashable, N: Hashable](_Placed[V, K, N], frozen=True, kw_only=True):
    """Owner leaving tree from place."""


class Moved[K: Hashable](msgspec.Struct, frozen=True, kw_only=True):
    """Owner changing parent or sibling position from before to place."""

    key: K
    before: Place[K]
    place: Place[K]


class Reparametrized[V, K: Hashable, N: Hashable](msgspec.Struct, frozen=True, kw_only=True):
    """Owner values changed or removed as prior rows, and changed or added as later rows."""

    key: K
    prior: tuple[tuple[N, V], ...] = ()
    later: tuple[tuple[N, V], ...] = ()

    @property
    def before(self) -> Mapping[N, V]:
        """Prior values by name."""
        return MappingProxyType(dict(self.prior))

    @property
    def after(self) -> Mapping[N, V]:
        """Later values by name."""
        return MappingProxyType(dict(self.later))

    @classmethod
    def of(cls, key: K, before: Mapping[N, V], after: Mapping[N, V], *, equal: Callable[[V, V], bool] = eq) -> Option[Self]:
        """Returns changed, removed, and added values."""
        prior, later = (tuple((name, value) for name, value in held.items() if name not in other or not equal(other[name], value)) for held, other in ((before, after), (after, before)))
        return Some(cls(key=key, prior=prior, later=later)) if prior or later else NOTHING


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
        for block in SequenceMatcher(None, sorted(target, key=lambda key: was[key].index), target, autojunk=False).get_matching_blocks()
        for key in target[block.b : block.b + block.size]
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
    rows = dict(chain(((key, owner.rows) for key, owner in state.rows if key not in gone), ((edit.key, edit.rows) for edit in held if isinstance(edit, Inserted))))
    for edit in (edit for edit in held if isinstance(edit, Reparametrized) and edit.key in rows):
        rows[edit.key] = tuple({**{name: value for prior in (edit.before,) for name, value in rows[edit.key] if name not in prior}, **edit.after}.items())
    order = {parent: [key for key in children if key not in lifted] for parent, children in chain(((NOTHING, state.roots),), ((Some(key), owner.children) for key, owner in state.rows))}
    for edit in sorted((edit for edit in held if isinstance(edit, Inserted | Moved)), key=lambda edit: edit.place.index):
        order.setdefault(edit.place.parent, []).insert(edit.place.index, edit.key)
    return Tree(roots=tuple(order[NOTHING]), rows=tuple((key, Owner(rows=values, children=tuple(order.get(Some(key), ())))) for key, values in rows.items()))


def transfer[V, K: Hashable, N: Hashable](target: Tree[V, K, N], source: Tree[V, K, N], *, equal: Callable[[V, V], bool] = eq) -> tuple[Reparametrized[V, K, N], ...]:
    """Returns source values for owners and names both share."""
    held = target.owners
    return tuple(
        edit
        for key, owner in source.owners.items()
        if key in held
        for before, after in ((held[key].values, owner.values),)
        for edit in Reparametrized[V, K, N].of(key, {name: value for name, value in before.items() if name in after}, {name: value for name, value in after.items() if name in before}, equal=equal).to_list()
    )


def revert[V, K: Hashable, N: Hashable](current: Tree[V, K, N], applied: Iterable[Reparametrized[V, K, N]], *, equal: Callable[[V, V], bool] = eq) -> tuple[Reparametrized[V, K, N], ...]:
    """Returns prior values where current matches applied."""
    owners = current.owners
    return tuple(
        undone
        for edit in applied
        if edit.key in owners
        for values, prior in ((owners[edit.key].values, edit.before),)
        for kept in ({name: value for name, value in edit.after.items() if name in prior and name in values and equal(values[name], value)},)
        for undone in Reparametrized[V, K, N].of(edit.key, kept, {name: value for name, value in prior.items() if name in kept}, equal=equal).to_list()
    )


# --- [WALKS]


def reached[T: Hashable](seeds: Iterable[T], children: Callable[[T], Iterable[T]], /) -> Block[T]:
    """Returns seeds and every node children reach from them, depth first in child order, each node once at its first reach."""
    seen, pending = dict[T, None](), [iter(seeds)]
    while pending:
        match next(((node,) for node in pending[-1] if node not in seen), ()):
            case (node,):
                seen[node] = None
                pending.append(iter(children(node)))
            case _:
                pending.pop()
    return Block(seen)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Deleted", "Edit", "Inserted", "Moved", "Owner", "Place", "Reparametrized", "Tree", "diff", "merge", "reached", "revert", "transfer"]
