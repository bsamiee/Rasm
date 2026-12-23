"""Walks live RNA and captures owned or referenced values under native paths."""

from collections.abc import Callable, Iterator, Mapping
import copy
from functools import partial
from itertools import chain
from typing import Final

import bpy
from expression import NOTHING, Option, option, Some
import numpy

from rasm.datablocks.rna.availability import effective
from rasm.datablocks.rna.collections import collection_rows
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import id_path, is_collection, Native, referenced, rna_definition, RnaPath, target_type
from rasm.records.trees import Owner, Tree

# --- [VALUES] ---------------------------------------------------------------------------

MAX_DEPTH: Final = 64

# --- [TYPES] ----------------------------------------------------------------------------


class Capture[W]:
    """One bounded recursive walk of a source into value tree rows with a call-local cycle guard."""

    __slots__ = ("expanded", "inactive", "native", "owned", "owner", "owners", "read", "roots", "seen", "selection", "source", "valued")

    def __init__(
        self,
        owner: Native,
        read: Callable[[Descriptor, Native, Option[Tree[W, RnaPath, RnaPath]]], Option[W]],
        selection: Option[tuple[Descriptor, ...]] = NOTHING,
        *,
        prior: Option[Tree[W, RnaPath, RnaPath]] = NOTHING,
        native: bool = False,
        nested: Option[tuple[Native, Descriptor, frozenset[tuple[int, str]]]] = NOTHING,
        owned: Callable[[str], bool] = lambda _: False,
        valued: Option[Callable[[Descriptor], bool]] = NOTHING,
        inactive: bool = False,
    ) -> None:
        """Initializes one capture walk with a local cycle-guard set."""
        self.owner, self.read, self.native, self.owned = owner, read, native or nested.is_some(), owned
        self.inactive = inactive
        self.valued = valued.default_with(lambda: partial(Descriptor.valued, native=self.native))
        match nested:
            case Some((source, descriptor, ancestors)):
                self.source, self.expanded, self.seen, self.selection = source, Some(descriptor), set(ancestors), Some((descriptor,))
            case _:
                self.source, self.expanded, self.seen, self.selection = owner, NOTHING, set(), selection
        self.roots, self.owners = prior.map(lambda tree: (tree.roots, dict(tree.rows))).default_value(((), {}))

    # --- [KEYS]

    @staticmethod
    def beneath(path: RnaPath, root: RnaPath) -> bool:
        """Whether path sits strictly under root."""
        return len(path) > len(root) and path[: len(root)] == root

    @staticmethod
    def address(struct: Native) -> tuple[int, str]:
        """Returns the call-local walk identity of a struct or collection for cycle detection."""
        return (struct.as_pointer() if isinstance(struct, bpy.types.bpy_struct) else id(struct), rna_definition(struct).identifier)

    def keyed(self, struct: Native, path: RnaPath) -> RnaPath:
        """Returns the row key of a struct, a native top-level walk keying by session UID and path."""
        match self.native, self.expanded.is_none():
            case True, True:
                block, at = referenced(self.owner, struct, path)
                return (block.session_uid, *at) if isinstance(block, bpy.types.ID) else path
            case _:
                return path

    # --- [WALKS]

    def tree(self, *, depth: int = 0) -> Tree[W, RnaPath, RnaPath]:
        """Returns selected or whole-source values under owner paths, preserving prior roots and rows."""
        ancestors = frozenset(self.seen)
        collected = self.selection.map(lambda descriptors: tuple(chain.from_iterable(self._picked(descriptor, ancestors, depth) for descriptor in descriptors))).default_with(
            lambda: self._walked(self.source, (), ancestors, depth)
        )
        roots = (*self.roots, *collected)
        nested = frozenset(child for held in self.owners.values() for child in held.children)
        return Tree(roots=tuple(dict.fromkeys(key for key in roots if key not in nested)), rows=tuple(self.owners.items()))

    def _picked(self, descriptor: Descriptor, above: frozenset[tuple[int, str]], depth: int) -> tuple[RnaPath, ...]:
        """Reads selected members, expanding array elements and enclosing native compounds via direct recursion."""
        if depth >= MAX_DEPTH:
            return ()
        match descriptor.owner_of(self.source, inactive=self.inactive):
            case Some(struct):
                pass
            case _:
                return ()
        inside = above | {self.address(struct)}

        def enclosure() -> Descriptor | None:
            source = self.source
            if not (self.native and self.expanded.is_none() and not is_collection(source) and not is_collection(struct)):
                return None
            enclosing = (
                Descriptor(root=type(self.source), owner=at[len(base) :], prop=found.prop)
                for base, path in id_path(source).map2(lambda base, own: (base, (*own, descriptor.prop.identifier)), id_path(struct)).to_list()
                for ancestor in struct.rna_ancestors()
                for at in id_path(ancestor).to_list()
                for found in Descriptor.saved(ancestor, owned=self.owned, inactive=self.inactive)
                if found.compound
                for prefix in ((*at, found.prop.identifier),)
                if self.beneath(prefix, base) and self.beneath(path, prefix)
            )
            return next(enclosing, None)

        if (found := enclosure()) is not None:
            return self._picked(found, above, depth + 1)
        if self.expanded != Some(descriptor) and self.valued(descriptor):
            key = self.keyed(struct, descriptor.owner)
            name: RnaPath = (descriptor.prop.identifier, *descriptor.coordinates)
            held = self.owners.get(key, Owner[W, RnaPath, RnaPath]())
            match name:
                case _ if self.native and any(self.beneath(key, (*at, *held_name)) for at, kept in self.owners.items() for held_name in kept.values):
                    return ()
                case _ if rows := tuple(self._values(descriptor, struct, held.values, inside, depth)):
                    self.owners[key] = copy.replace(held, rows=(*held.rows, *rows))
                    return (key,)
                case _:
                    return (key,) if any(path[: len(name)] == name or path == name[:1] for path in held.values) else ()

        nested = self._branched(struct, descriptor.owner, descriptor.prop, inside, depth, selected=True)
        if self.expanded != Some(descriptor) and not isinstance(descriptor.prop, bpy.types.CollectionProperty):
            return nested
        parent = self.owners.setdefault(descriptor.owner, Owner())
        self.owners[descriptor.owner] = copy.replace(parent, children=tuple(dict.fromkeys((*parent.children, *nested))))
        return (descriptor.owner,)

    def _walked(self, struct: Native, path: RnaPath, above: frozenset[tuple[int, str]], depth: int) -> tuple[RnaPath, ...]:
        """Reserves one unseen owner, reads values and descendants directly, and returns its key tuple."""
        if depth >= MAX_DEPTH:
            return ()
        identity_key = self.address(struct)
        if identity_key in self.seen:
            return ()
        self.seen.add(identity_key)
        inside, key = above | {identity_key}, self.keyed(struct, path)
        members = (
            *Descriptor.saved(struct, owned=self.owned, inactive=self.inactive),
            *(
                Descriptor(root=type(struct), prop=prop)
                for prop in option.of_optional(rna_definition(struct).name_property).filter(lambda prop: self.expanded.is_some() and not prop.is_readonly).to_list()
            ),
        )
        held = self.owners.setdefault(key, Owner())
        rows = tuple(row for descriptor in members if self.valued(descriptor) for row in self._values(descriptor, struct, held.values, inside, depth))
        nested = tuple(child for descriptor in members if not (self.native and descriptor.compound) for child in self._branched(struct, path, descriptor.prop, inside, depth))
        self.owners[key] = Owner(rows=(*held.rows, *rows), children=tuple(dict.fromkeys((*held.children, *nested))))
        return (key,)

    def _branched(self, struct: Native, key: RnaPath, prop: bpy.types.Property, inside: frozenset[tuple[int, str]], depth: int, *, selected: bool = False) -> tuple[RnaPath, ...]:
        """Returns pointer or collection child keys in native order."""
        if depth >= MAX_DEPTH:
            return ()
        path = (*key, prop.identifier)
        match prop:
            case bpy.types.CollectionProperty():
                kind = target_type(prop)
                match kind is not None and issubclass(kind, bpy.types.ID), path in self.owners:
                    case True, _ if not selected:
                        return ()
                    case _, True:
                        return (path,)
                    case True, _:
                        children = ()
                    case _:
                        children = tuple(child for step, item in collection_rows(struct, prop, indexed=self.expanded.is_some()) for child in self._walked(item, (*path, step), inside, depth + 1))
                match children:
                    case () if not selected and getattr(struct, prop.identifier):
                        return ()
                    case _:
                        self.owners[path] = Owner(children=children)
                        return (path,)
            case bpy.types.PointerProperty(is_readonly=True):
                kind = target_type(prop)
                if kind is not None and issubclass(kind, bpy.types.ID):
                    return ()
                child = getattr(struct, prop.identifier)
                return self._walked(child, path, inside, depth + 1) if child is not None and (self.inactive or effective(child)) else ()
            case _:
                return ()

    def _values(self, descriptor: Descriptor, struct: Native, prior: Mapping[RnaPath, W], inside: frozenset[tuple[int, str]], depth: int) -> Iterator[tuple[RnaPath, W]]:
        name = descriptor.prop.identifier
        arrayed = not descriptor.coordinates and isinstance(descriptor.prop, bpy.types.BoolProperty | bpy.types.IntProperty | bpy.types.FloatProperty) and descriptor.prop.is_array
        indices = numpy.ndindex(*Descriptor.dimensions(descriptor.prop)) if arrayed and any(len(path) > 1 and path[0] == name for path in prior) else (descriptor.coordinates,)
        return (((name, *at), value) for at in indices if (name,) not in prior and (name, *at) not in prior for value in self._read_value(descriptor.element(at), struct, inside, depth).to_list())

    def _read_value(self, descriptor: Descriptor, struct: Native, inside: frozenset[tuple[int, str]], depth: int) -> Option[W]:
        """Expands native compounds via bounded recursion before reading one member."""
        compound: Option[Tree[W, RnaPath, RnaPath]] = (
            Some(
                Capture(
                    self.owner, self.read, nested=Some((struct, Descriptor(root=type(struct), prop=descriptor.prop), inside)), owned=self.owned, valued=Some(self.valued), inactive=self.inactive
                ).tree(depth=depth + 1)
            )
            if self.native and descriptor.compound and depth < MAX_DEPTH
            else NOTHING
        )
        return self.read(descriptor, struct, compound)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Capture"]
