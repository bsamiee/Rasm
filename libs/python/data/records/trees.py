"""Trees of keyed nodes holding named values, the edits between two of them, and the changes that undo an edit."""

from bisect import bisect_left
from collections import defaultdict
from collections.abc import Callable, Collection, Hashable, Iterable, Iterator, Mapping
from functools import cached_property, reduce
from itertools import chain, filterfalse
from operator import eq
from types import MappingProxyType
from typing import final, Self

from expression import NOTHING, Option, Some
import msgspec

from rasm.records.iterables import grouped

# --- [TYPES] ----------------------------------------------------------------------------


class Node[V, K: Hashable, N: Hashable](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Named values of one node, each name any hashable a JSON array encodes, and the keys of its children in order."""

    rows: tuple[tuple[N, V], ...] = ()
    children: tuple[K, ...] = ()

    @cached_property
    def values(self) -> Mapping[N, V]:
        """Values by name."""
        return MappingProxyType(dict(self.rows))


class Position[K: Hashable](msgspec.Struct, frozen=True, kw_only=True):
    """Index of a node among the children of its parent, or among the roots."""

    parent: Option[K]
    index: int


class _Placed[V, K: Hashable, N: Hashable](msgspec.Struct, frozen=True, kw_only=True):
    """Node with its values at a position."""

    key: K
    position: Position[K]
    rows: tuple[tuple[N, V], ...] = ()


@final
class Inserted[V, K: Hashable, N: Hashable](_Placed[V, K, N], frozen=True, kw_only=True):
    """Node entering a tree."""


@final
class Deleted[V, K: Hashable, N: Hashable](_Placed[V, K, N], frozen=True, kw_only=True):
    """Node leaving a tree."""


@final
class Moved[K: Hashable](msgspec.Struct, frozen=True, kw_only=True):
    """Node taking another parent or another place among its siblings."""

    key: K
    before: Position[K]
    position: Position[K]


@final
class Changed[V, K: Hashable, N: Hashable](msgspec.Struct, frozen=True, kw_only=True):
    """Values of one node an edit changed, removed names in `before` alone and added names in `after` alone."""

    key: K
    before: Mapping[N, V]
    after: Mapping[N, V]


type Edit[V, K: Hashable, N: Hashable] = Inserted[V, K, N] | Deleted[V, K, N] | Moved[K] | Changed[V, K, N]


class Tree[V, K: Hashable, N: Hashable](msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Nodes by stable key, ordered under their parents."""

    roots: tuple[K, ...]
    rows: tuple[tuple[K, Node[V, K, N]], ...]

    @cached_property
    def nodes(self) -> Mapping[K, Node[V, K, N]]:
        """Nodes by key."""
        return MappingProxyType(dict(self.rows))

    def positions(self) -> dict[K, Position[K]]:
        """Returns the position of each node."""
        return {key: Position(parent=parent, index=index) for parent, children in _siblings(self) for index, key in enumerate(children)}

    # --- [COMPOSITION]

    @classmethod
    def joined(cls, trees: Collection[Self], /) -> Self:
        """Concatenates trees in order, the last node winning where keys repeat."""
        return cls(roots=tuple(key for tree in trees for key in tree.roots), rows=tuple(dict(row for tree in trees for row in tree.rows).items()))

    def merged(self, other: Self, /) -> Self:
        """Returns the nodes of both trees, a node both hold taking other's children and other's values over this tree's, and this tree's roots before the ones other adds."""
        held = self.nodes
        entering = {key: msgspec.structs.replace(node, rows=tuple(({**held[key].values, **node.values}).items())) if key in held else node for key, node in other.nodes.items()}
        return msgspec.structs.replace(self, roots=tuple(dict.fromkeys((*self.roots, *other.roots))), rows=tuple({**held, **entering}.items()))

    # --- [EDITS]

    def diff(self, after: Self, /, *, equal: Callable[[V, V], bool] = eq) -> tuple[Edit[V, K, N], ...]:
        """Returns the edits turning this tree into `after`: deletions, changed values, then the fewest moves with the insertions in the order of `after`."""
        was, now = self.positions(), after.positions()
        old, new = self.nodes, after.nodes
        kept = frozenset(chain.from_iterable(_rising({key: was[key].index for key in siblings if key in was and was[key].parent == parent}) for parent, siblings in _siblings(after)))
        return (
            *(Deleted(key=key, position=was[key], rows=node.rows) for key, node in old.items() if key not in new),
            *(edit for key, node in new.items() if key in old for edit in _changed(key, old[key].values, node.values, equal=equal)),
            *(Moved(key=key, before=was[key], position=position) if key in was else Inserted(key=key, position=position, rows=new[key].rows) for key, position in now.items() if key not in kept),
        )

    def updates_from(self, source: Self, /, *, equal: Callable[[V, V], bool] = eq) -> tuple[Changed[V, K, N], ...]:
        """Returns the changes giving this tree source's values, for the nodes and names both hold."""
        held = self.nodes
        return tuple(
            edit for key, node in source.nodes.items() if key in held for edit in _changed(key, held[key].values, node.values, equal=equal, names=held[key].values.keys() & node.values.keys())
        )

    def reversals(self, applied: Iterable[Changed[V, K, N]], /, *, equal: Callable[[V, V], bool] = eq) -> tuple[Changed[V, K, N], ...]:
        """Returns the changes undoing earlier ones, leaving each value something else has changed since."""

        def undone(edit: Changed[V, K, N], values: Mapping[N, V], /) -> tuple[Changed[V, K, N], ...]:
            present = {name for name, value in edit.after.items() if name in values and equal(values[name], value)}
            return _changed(edit.key, edit.after, edit.before, equal=equal, names=present | (edit.before.keys() - edit.after.keys() - values.keys()))

        nodes = self.nodes
        return tuple(change for edit in applied if edit.key in nodes for change in undone(edit, nodes[edit.key].values))

    def patched(self, edits: Iterable[Edit[V, K, N]], /) -> Self:
        """Applies edits, changed values in edit order and entering nodes by their index, names keeping their order in a node."""
        held = tuple(edits)
        gone = frozenset(edit.key for edit in held if isinstance(edit, Deleted))
        lifted = gone.union(edit.key for edit in held if isinstance(edit, Moved))
        nodes = {key: node for key, node in self.rows if key not in gone} | {edit.key: Node(rows=edit.rows) for edit in held if isinstance(edit, Inserted)}
        changed = grouped((edit.key, edit) for edit in held if isinstance(edit, Changed))

        def applied(values: tuple[tuple[N, V], ...], edit: Changed[V, K, N], /) -> tuple[tuple[N, V], ...]:
            removed = edit.before.keys() - edit.after.keys()
            return tuple({**{name: value for name, value in values if name not in removed}, **edit.after}.items())

        order: defaultdict[Option[K], list[K]] = defaultdict(list, {parent: list(filterfalse(lifted.__contains__, children)) for parent, children in _siblings(self)})
        for edit in sorted((edit for edit in held if isinstance(edit, Inserted | Moved)), key=lambda edit: edit.position.index):
            order[edit.position.parent].insert(edit.position.index, edit.key)

        def updated(key: K, node: Node[V, K, N], /) -> Node[V, K, N]:
            rows = reduce(applied, changed.get(key, ()), node.rows)
            children = tuple(order.get(Some(key), ()))
            return node if rows is node.rows and children == node.children else msgspec.structs.replace(node, rows=rows, children=children)

        return msgspec.structs.replace(self, roots=tuple(order[NOTHING]), rows=tuple((key, updated(key, node)) for key, node in nodes.items()))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _siblings[V, K: Hashable, N: Hashable](tree: Tree[V, K, N], /) -> Iterable[tuple[Option[K], tuple[K, ...]]]:
    return chain(((NOTHING, tree.roots),), ((Some(key), node.children) for key, node in tree.nodes.items()))


def _rising[K](indexes: Mapping[K, int], /) -> Iterator[K]:
    """Yields the longest run of keys whose indexes rise, last key first, by patience sorting."""
    keys = tuple(indexes)
    ends: list[int] = []
    last: list[int] = []
    prior: list[int] = []
    for at, index in enumerate(indexes.values()):
        length = bisect_left(ends, index)
        prior.append(last[length - 1] if length else -1)
        ends[length : length + 1], last[length : length + 1] = (index,), (at,)
    at = last[-1] if last else -1
    while at >= 0:
        yield keys[at]
        at = prior[at]


def _changed[V, K: Hashable, N: Hashable](key: K, before: Mapping[N, V], after: Mapping[N, V], /, *, equal: Callable[[V, V], bool], names: Collection[N] | None = None) -> tuple[Changed[V, K, N], ...]:
    added = after.keys() - before.keys()
    revised = {name for name, value in before.items() if (names is None or name in names) and (name not in after or not equal(after[name], value))}
    changed = revised | (added if names is None else {name for name in added if name in names})
    if not changed:
        return ()
    prior, later = (MappingProxyType({name: value for name, value in held.items() if name in changed}) for held in (before, after))
    return (Changed(key=key, before=prior, after=later),)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Changed", "Deleted", "Edit", "Inserted", "Moved", "Node", "Position", "Tree"]
