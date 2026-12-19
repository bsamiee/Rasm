"""Keyed owner trees with their edits, and walks reaching each node once."""

from collections import defaultdict, deque
from collections.abc import Callable, Collection, Hashable, Iterable, Iterator, Mapping
from difflib import SequenceMatcher
from functools import cached_property, reduce
from itertools import chain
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

    @cached_property
    def owners(self) -> Mapping[K, Owner[V, K, N]]:
        """Owners by key."""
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


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [TREES]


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
    """Applies edits drawn against state, value changes of one owner in edit order and entering owners by target index."""
    held = tuple(edits)
    gone = frozenset(edit.key for edit in held if isinstance(edit, Deleted))
    lifted = gone.union(edit.key for edit in held if isinstance(edit, Moved))
    rows = {key: owner.rows for key, owner in state.rows if key not in gone} | {edit.key: edit.rows for edit in held if isinstance(edit, Inserted)}
    changed: defaultdict[K, list[Reparametrized[V, K, N]]] = defaultdict(list)
    for edit in held:
        if isinstance(edit, Reparametrized):
            changed[edit.key].append(edit)

    def applied(values: tuple[tuple[N, V], ...], edit: Reparametrized[V, K, N], /) -> tuple[tuple[N, V], ...]:
        return tuple({**{name: value for name, value in values if name not in edit.before}, **edit.after}.items())

    order: defaultdict[Option[K], deque[K]] = defaultdict(deque, {parent: deque(key for key in children if key not in lifted) for parent, children in _siblings(state)})
    entering = sorted((edit for edit in held if isinstance(edit, Inserted | Moved)), key=lambda edit: edit.place.index)
    seq.iter(lambda edit: order[edit.place.parent].insert(edit.place.index, edit.key))(entering)
    return Tree(roots=tuple(order[NOTHING]), rows=tuple((key, Owner(rows=reduce(applied, changed.get(key, ()), row), children=tuple(order.get(Some(key), ())))) for key, row in rows.items()))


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


# --- [WALKS]


def reached[T: Hashable | type](seeds: Iterable[T], children: Callable[[T], Iterable[T]], /) -> Block[T]:
    """Returns seeds and every node children reach from them, depth first in child order, each node once at its first reach."""

    def walked() -> Iterator[T]:
        seen, pending = set[T](), [iter(seeds)]
        while pending:
            for node in pending[-1]:
                if node not in seen:
                    seen.add(node)
                    pending.append(iter(children(node)))
                    yield node
                    break
            else:
                pending.pop()

    return Block(walked())
