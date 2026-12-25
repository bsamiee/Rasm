"""Keyed owner trees with their edits, values gathered by key, and walks reaching each node once."""

from collections import defaultdict
from collections.abc import Callable, Collection, Hashable, Iterable, Iterator, Mapping
from difflib import SequenceMatcher
from functools import cached_property, reduce
from itertools import chain, filterfalse
from operator import eq
from types import MappingProxyType
from typing import final, Self

from expression import NOTHING, Option, Some
from expression.collections import Block
import msgspec

# --- [TYPES] ----------------------------------------------------------------------------


class Owner[V, K: Hashable, N: Hashable](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Owner value rows, any hashable name a JSON array encodes, with ordered child keys."""

    rows: tuple[tuple[N, V], ...] = ()
    children: tuple[K, ...] = ()

    @cached_property
    def values(self) -> Mapping[N, V]:
        """Values by name."""
        return MappingProxyType(dict(self.rows))


class Place[K: Hashable](msgspec.Struct, frozen=True, kw_only=True):
    """Sibling index under parent or among roots."""

    parent: Option[K]
    index: int


class Tree[V, K: Hashable, N: Hashable](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Owners by stable key, ordered under parents."""

    roots: tuple[K, ...]
    rows: tuple[tuple[K, Owner[V, K, N]], ...]

    @classmethod
    def joined(cls, trees: Collection[Self]) -> Self:
        """Concatenates trees in order."""
        return cls(roots=tuple(key for tree in trees for key in tree.roots), rows=tuple(dict(row for tree in trees for row in tree.rows).items()))

    @cached_property
    def owners(self) -> Mapping[K, Owner[V, K, N]]:
        """Owners by key."""
        return MappingProxyType(dict(self.rows))

    def merged(self, other: Self) -> Self:
        """Returns owners of both trees, an owner both hold taking other's children and other's values over this tree's.

        Args:
            other: Tree whose owners and values win.

        Returns:
            Tree with this tree's roots, then other's roots it lacks.
        """
        held = self.owners
        entering = {key: msgspec.structs.replace(owner, rows=tuple(({**held[key].values, **owner.values}).items())) if key in held else owner for key, owner in other.owners.items()}
        return msgspec.structs.replace(self, roots=tuple(dict.fromkeys((*self.roots, *other.roots))), rows=tuple({**held, **entering}.items()))

    def places(self) -> dict[K, Place[K]]:
        """Returns place per owner."""
        return {key: Place(parent=parent, index=index) for parent, children in _siblings(self) for index, key in enumerate(children)}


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


type Edit[V, K: Hashable, N: Hashable] = Inserted[V, K, N] | Deleted[V, K, N] | Moved[K] | Reparametrized[V, K, N]

# --- [OPERATIONS] -----------------------------------------------------------------------


def _siblings[V, K: Hashable, N: Hashable](tree: Tree[V, K, N], /) -> Iterable[tuple[Option[K], tuple[K, ...]]]:
    return chain(((NOTHING, tree.roots),), ((Some(key), owner.children) for key, owner in tree.owners.items()))


def _changed[V, K: Hashable, N: Hashable](
    key: K, before: Mapping[N, V], after: Mapping[N, V], equal: Callable[[V, V], bool], /, *, names: Collection[N] | None = None
) -> tuple[Reparametrized[V, K, N], ...]:
    added = after.keys() - before.keys()
    revised = {name for name, value in before.items() if (names is None or name in names) and (name not in after or not equal(after[name], value))}
    changed = revised | (added if names is None else {name for name in added if name in names})
    if not changed:
        return ()
    prior, later = (MappingProxyType({name: value for name, value in held.items() if name in changed}) for held in (before, after))
    return (Reparametrized(key=key, before=prior, after=later),)


def diff[V, K: Hashable, N: Hashable](before: Tree[V, K, N], after: Tree[V, K, N], *, equal: Callable[[V, V], bool] = eq) -> tuple[Edit[V, K, N], ...]:
    """Returns deletions, value changes, and target-ordered moves and insertions."""
    was, now = before.places(), after.places()
    old, new = before.owners, after.owners
    kept = frozenset(
        key
        for parent, siblings in _siblings(after)
        for target in (tuple(key for key in siblings if key in was and was[key].parent == parent),)
        for _, start, size in SequenceMatcher(None, sorted(target, key=lambda key: was[key].index), target, autojunk=False).get_matching_blocks()
        for key in target[start : start + size]
    )
    return (
        *(Deleted(key=key, place=was[key], rows=owner.rows) for key, owner in old.items() if key not in new),
        *(edit for key, owner in new.items() if key in old for edit in _changed(key, old[key].values, owner.values, equal)),
        *(Moved(key=key, before=was[key], place=place) if key in was else Inserted(key=key, place=place, rows=new[key].rows) for key, place in now.items() if key not in kept),
    )


def merge[V, K: Hashable, N: Hashable](state: Tree[V, K, N], edits: Iterable[Edit[V, K, N]]) -> Tree[V, K, N]:
    """Applies value changes in edit order, retaining field positions and placing entering owners by target index."""
    held = tuple(edits)
    gone = frozenset(edit.key for edit in held if isinstance(edit, Deleted))
    lifted = gone.union(edit.key for edit in held if isinstance(edit, Moved))
    owners = {key: owner for key, owner in state.rows if key not in gone} | {edit.key: Owner(rows=edit.rows) for edit in held if isinstance(edit, Inserted)}
    changed = gathered((edit.key, edit) for edit in held if isinstance(edit, Reparametrized))

    def applied(values: tuple[tuple[N, V], ...], edit: Reparametrized[V, K, N], /) -> tuple[tuple[N, V], ...]:
        removed = edit.before.keys() - edit.after.keys()
        return tuple({**{name: value for name, value in values if name not in removed}, **edit.after}.items())

    order: defaultdict[Option[K], list[K]] = defaultdict(list, {parent: list(filterfalse(lifted.__contains__, children)) for parent, children in _siblings(state)})
    for edit in sorted((edit for edit in held if isinstance(edit, Inserted | Moved)), key=lambda edit: edit.place.index):
        order[edit.place.parent].insert(edit.place.index, edit.key)

    def updated(key: K, owner: Owner[V, K, N], /) -> Owner[V, K, N]:
        rows = reduce(applied, changed.get(key, ()), owner.rows)
        children = tuple(order.get(Some(key), ()))
        return owner if rows is owner.rows and children == owner.children else msgspec.structs.replace(owner, rows=rows, children=children)

    return msgspec.structs.replace(state, roots=tuple(order[NOTHING]), rows=tuple((key, updated(key, owner)) for key, owner in owners.items()))


def transfer[V, K: Hashable, N: Hashable](target: Tree[V, K, N], source: Tree[V, K, N], *, equal: Callable[[V, V], bool] = eq) -> tuple[Reparametrized[V, K, N], ...]:
    """Returns source values for owners and names both share."""
    held = target.owners
    return tuple(edit for key, owner in source.owners.items() if key in held for edit in _changed(key, held[key].values, owner.values, equal, names=held[key].values.keys() & owner.values.keys()))


def revert[V, K: Hashable, N: Hashable](current: Tree[V, K, N], applied: Iterable[Reparametrized[V, K, N]], *, equal: Callable[[V, V], bool] = eq) -> tuple[Reparametrized[V, K, N], ...]:
    """Reverses each field edit whose applied value or absence still matches the current tree."""
    owners = current.owners

    def reversed_fields(edit: Reparametrized[V, K, N], values: Mapping[N, V], /) -> tuple[Reparametrized[V, K, N], ...]:
        present = {name for name, value in edit.after.items() if name in values and equal(values[name], value)}
        unchanged = present | (edit.before.keys() - edit.after.keys() - values.keys())
        return _changed(edit.key, edit.after, edit.before, equal, names=unchanged)

    return tuple(undone for edit in applied if edit.key in owners for undone in reversed_fields(edit, owners[edit.key].values))


def gathered[K: Hashable, V](rows: Iterable[tuple[K, V]], /) -> dict[K, tuple[V, ...]]:
    """Returns the values of each key, keys and values in the order the rows first show them."""
    held: defaultdict[K, list[V]] = defaultdict(list)
    for key, value in rows:
        held[key].append(value)
    return {key: tuple(values) for key, values in held.items()}


def reached[T: Hashable | type](seeds: Iterable[T], children: Callable[[T], Iterable[T]], /) -> Block[T]:
    """Returns seeds and every node children reach from them, depth first in child order, each node once at its first reach."""

    def walked() -> Iterator[T]:
        seen = set[T]()
        pending = [filterfalse(seen.__contains__, seeds)]
        while pending:
            for node in pending[-1]:
                seen.add(node)
                pending.append(filterfalse(seen.__contains__, children(node)))
                yield node
                break
            else:
                pending.pop()

    return Block(walked())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Deleted", "Edit", "Inserted", "Moved", "Owner", "Place", "Reparametrized", "Tree", "diff", "gathered", "merge", "reached", "revert", "transfer"]
