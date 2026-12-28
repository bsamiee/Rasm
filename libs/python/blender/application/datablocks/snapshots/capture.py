"""Reads the values a struct owns, selected or whole, into a tree by data path."""

from collections.abc import Callable, Iterator, Mapping
import copy
from functools import partial
from itertools import chain, compress

import bpy
from expression import NOTHING, Option, option, Some
import numpy

from rasm.datablocks.rna.availability import effective
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import beneath, indexed, joined
from rasm.datablocks.rna.structs import collection_items, rna_definition, RnaOwner, target_type
from rasm.datablocks.rna.writes import Held, MAX_DEPTH
from rasm.records.trees import Node, Tree

# --- [TYPES] ----------------------------------------------------------------------------

type Ancestors = frozenset[tuple[int, str]]


class Capture[W]:
    """One walk of a source into a value tree, entering each struct once.

    `read` takes a property, the struct holding it, and the structs already entered above it.
    """

    __slots__ = ("expanded", "inactive", "nodes", "owned", "read", "seen", "selection", "source", "valued")

    def __init__(
        self,
        source: RnaOwner,
        read: Callable[[Descriptor, RnaOwner, Ancestors], Option[W]],
        selection: Option[tuple[Descriptor, ...]] = NOTHING,
        *,
        expanded: Option[tuple[Descriptor, Ancestors]] = NOTHING,
        owned: Callable[[str], bool] = lambda _: False,
        valued: Callable[[Descriptor], bool] = Descriptor.valued,
        inactive: bool = False,
    ) -> None:
        """Sets the source and what the walk reads, `expanded` naming the one curve or collection to enter in place of a selection."""
        self.source, self.read, self.owned, self.valued, self.inactive = source, read, owned, valued, inactive
        self.expanded = expanded.map(lambda held: held[0]).to_optional()
        self.selection = expanded.map(lambda held: (held[0],)).or_else(selection)
        self.seen: set[tuple[int, str]] = set(expanded.map(lambda held: held[1]).default_value(frozenset()))
        self.nodes: dict[str, Node[W, str, str]] = {}

    @staticmethod
    def address(struct: RnaOwner) -> tuple[int, str]:
        """Returns what tells a struct or collection apart within the walk."""
        return (struct.as_pointer() if isinstance(struct, bpy.types.bpy_struct) else id(struct), rna_definition(struct).identifier)

    def tree(self) -> Tree[W, str, str]:
        """Returns the selected or whole-source values under owner paths."""
        above = frozenset(self.seen)
        roots = self.selection.map(lambda descriptors: tuple(chain.from_iterable(self._picked(descriptor, above) for descriptor in descriptors))).default_with(
            lambda: self._walked(self.source, "", above, 0)
        )
        nested = frozenset(child for held in self.nodes.values() for child in held.children)
        return Tree(roots=tuple(dict.fromkeys(key for key in roots if key not in nested)), rows=tuple(self.nodes.items()))

    # --- [WALKS]

    def _picked(self, descriptor: Descriptor, above: Ancestors) -> tuple[str, ...]:
        """Reads one selected member, or the values under a selected pointer or collection."""
        match descriptor.owner_of(self.source, inactive=self.inactive):
            case Some(struct):
                pass
            case _:
                return ()
        key, inside, expanding = descriptor.owner, above | {self.address(struct)}, self.expanded == descriptor
        if not expanding and self.valued(descriptor):
            held = self.nodes.get(key, Node[W, str, str]())
            name = indexed(descriptor.prop.identifier, descriptor.coordinates)
            if rows := tuple(self._values(descriptor, struct, held.values, inside)):
                self.nodes[key] = copy.replace(held, rows=(*held.rows, *rows))
                return (key,)
            return (key,) if any(beneath(path, name) or path == descriptor.prop.identifier for path in held.values) else ()
        nested = self._branched(struct, key, descriptor.prop, inside, 0, selected=True)
        if not expanding and not isinstance(descriptor.prop, bpy.types.CollectionProperty):
            return nested
        parent = self.nodes.setdefault(key, Node())
        self.nodes[key] = copy.replace(parent, children=tuple(dict.fromkeys((*parent.children, *nested))))
        return (key,)

    def _walked(self, struct: RnaOwner, path: str, above: Ancestors, depth: int) -> tuple[str, ...]:
        """Reads a struct not entered before and what it owns, returning its path."""
        identity = self.address(struct)
        if depth >= MAX_DEPTH or identity in self.seen:
            return ()
        self.seen.add(identity)
        inside = above | {identity}
        named = option.of_optional(rna_definition(struct).name_property).filter(lambda prop: self.expanded is not None and not prop.is_readonly)
        members = (*Descriptor.saved(struct, owned=self.owned, inactive=self.inactive), *(Descriptor(root=type(struct), prop=prop) for prop in named.to_list()))
        held = self.nodes.setdefault(path, Node())
        whole = tuple(map(self.valued, members))
        rows = tuple(row for descriptor in compress(members, whole) for row in self._values(descriptor, struct, held.values, inside))
        nested = tuple(child for descriptor, valued in zip(members, whole) if not valued for child in self._branched(struct, path, descriptor.prop, inside, depth))
        self.nodes[path] = Node(rows=(*held.rows, *rows), children=tuple(dict.fromkeys((*held.children, *nested))))
        return (path,)

    def _branched(self, struct: RnaOwner, key: str, prop: bpy.types.Property, inside: Ancestors, depth: int, *, selected: bool = False) -> tuple[str, ...]:
        """Enters a pointer or collection and returns the paths found there in native order."""
        path = joined(key, prop.identifier)
        match prop:
            case bpy.types.CollectionProperty():
                kind = target_type(prop)
                ids = kind is not None and issubclass(kind, bpy.types.ID)
                if ids and not selected:
                    return ()
                if path in self.nodes:
                    return (path,)
                items = () if ids else collection_items(struct, prop, indexed=self.expanded is not None)
                children = tuple(child for at, entry in items for child in self._walked(entry, joined(path, at), inside, depth + 1))
                if not children and not selected and getattr(struct, prop.identifier):
                    return ()
                self.nodes[path] = Node(children=children)
                return (path,)
            case bpy.types.PointerProperty(is_readonly=True):
                kind = target_type(prop)
                if kind is not None and issubclass(kind, bpy.types.ID):
                    return ()
                child = getattr(struct, prop.identifier)
                return self._walked(child, path, inside, depth + 1) if child is not None and (self.inactive or effective(child)) else ()
            case _:
                return ()

    def _values(self, descriptor: Descriptor, struct: RnaOwner, prior: Mapping[str, W], inside: Ancestors) -> Iterator[tuple[str, W]]:
        name = descriptor.prop.identifier
        arrayed = not descriptor.coordinates and isinstance(descriptor.prop, bpy.types.BoolProperty | bpy.types.IntProperty | bpy.types.FloatProperty) and descriptor.prop.is_array
        indices = numpy.ndindex(*Descriptor.dimensions(descriptor.prop)) if arrayed and any(path.startswith(f"{name}[") for path in prior) else (descriptor.coordinates,)
        return (
            (at, value)
            for coordinates in indices
            for at in (indexed(name, coordinates),)
            if name not in prior and at not in prior
            for value in self.read(descriptor.element(coordinates), struct, inside).to_list()
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def held_value(owner: RnaOwner, path: str, /) -> Option[Held]:
    """Reads what a write to the path would replace, a curve or collection as the tree of its values, Nothing for a missing path or an enum without an item."""
    return Descriptor.located(owner, path).to_option().bind(lambda found: _held(found[1], found[0], frozenset()))


def _held(descriptor: Descriptor, struct: RnaOwner, above: Ancestors, /) -> Option[Held]:
    if descriptor.compound:
        walk = Capture[Held](struct, _held, expanded=Some((Descriptor(root=type(struct), prop=descriptor.prop), above)), valued=partial(Descriptor.valued, native=True), inactive=True)
        return Some(walk.tree())
    return descriptor.restorable(struct)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Capture"]
