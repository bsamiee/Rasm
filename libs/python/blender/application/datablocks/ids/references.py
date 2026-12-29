"""Data-blocks named past the moment they are read: by session identity, by name and library, and through the data-block that embeds them."""

from collections.abc import Iterable, Iterator, Mapping
from functools import cache
from itertools import chain
from types import MappingProxyType
from typing import Final, final, Self

import bpy
from expression import Option, option, try_downcast
import msgspec

from rasm.records.faults import Outcome, present
from rasm.records.iterables import grouped

# --- [VALUES] ---------------------------------------------------------------------------

ID_COLLECTIONS: Final[Mapping[type, str]] = MappingProxyType({
    type(prop.fixed_type): prop.identifier for prop in bpy.types.BlendData.bl_rna.properties if isinstance(prop, bpy.types.CollectionProperty)
})

# --- [TYPES] ----------------------------------------------------------------------------


@final
class IdName(msgspec.Struct, frozen=True, kw_only=True):
    """Name of a data-block and the file of the library it is linked from, the text a stored record keeps."""

    name: str
    library: str | None = None

    @classmethod
    def of(cls, block: bpy.types.ID) -> Self:
        """Returns block name with library path when linked."""
        library = block.library
        return cls(name=block.name, library=library.filepath if library is not None else None)

    def resolve[T: bpy.types.ID](self, kind: type[T], *, data: bpy.types.BlendData | None = None) -> Outcome[T]:
        """Returns the named data-block of a type, one packed into this file included, an absent fault where there is none."""
        collection = getattr(bpy.data if data is None else data, collection_name(kind))
        found = collection.get((self.name, self.library))
        if self.library is not None and not isinstance(found, kind):
            found = next((block for block in collection if isinstance(block, kind) and block.is_linked_packed and self == IdName.of(block)), None)
        return present(collection, self.name, try_downcast(kind, found))


class IdReference[T: bpy.types.ID](msgspec.Struct, frozen=True, kw_only=True):
    """Original data-block held through undo, renames and library reloads until another file opens.

    A local data-block is held by its session UID. A linked one is held by its library's session UID and its own name, as each load of a library gives its data-blocks new session UIDs.
    An override that Blender rebuilds while it resyncs is a new data-block, which `Ownership.blocks` still finds.
    """

    kind: type[T]
    uid: int
    name: str | None = None
    owner: tuple[type[bpy.types.ID], bpy.types.PointerProperty] | None = None

    @classmethod
    def of(cls, block: T, *, data: bpy.types.BlendData | None = None) -> Self:
        """Captures the original of a data-block. An embedded tree is held through the data-block it belongs to."""
        original = block.original or block
        root, member = embedding(original, bpy.data if data is None else data) or (original, None)
        uid, name = _address(root)
        return cls(kind=type(block), uid=uid, name=name, owner=(type(root), member) if member is not None else None)

    def resolve(self, *, data: bpy.types.BlendData | None = None) -> Outcome[T]:
        """Returns the data-block this names now, an absent fault once it is removed."""
        return present(self.kind, self.name or self.uid, next((block for _, block in _resolved((self,), data)), None))

    @staticmethod
    def live[B: bpy.types.ID](references: "Iterable[IdReference[B]]", *, data: bpy.types.BlendData | None = None) -> "dict[IdReference[B], B]":
        """Returns the data-block each reference names now, removed ones left out, reading every collection once."""
        held = tuple(references)
        found = dict(_resolved(held, data))
        return {reference: found[reference] for reference in held if reference in found}


# --- [OPERATIONS] -----------------------------------------------------------------------


def _resolved[T: bpy.types.ID](references: Iterable[IdReference[T]], data: bpy.types.BlendData | None, /) -> Iterator[tuple[IdReference[T], T]]:
    database = bpy.data if data is None else data
    collections = grouped((collection_name(reference.kind if reference.owner is None else reference.owner[0]), reference) for reference in references)
    for name, wanted in collections.items():
        by_address = grouped(((reference.uid, reference.name), reference) for reference in wanted)
        matching = ((reference, root) for root in getattr(database, name) for reference in by_address.get(_address(root), ()))
        for reference, root in matching:
            value = root if reference.owner is None else getattr(root, reference.owner[1].identifier)
            if isinstance(value, reference.kind):
                yield reference, value


@cache
def collection_name(kind: type[bpy.types.ID]) -> str:
    """Returns BlendData collection name for kind's nearest MRO type."""
    return next(ID_COLLECTIONS[parent] for parent in kind.__mro__ if parent in ID_COLLECTIONS)


def _address(root: bpy.types.ID, /) -> tuple[int, str | None]:
    library = root.library
    return (root.session_uid, None) if library is None else (library.session_uid, root.name)


# --- [EMBEDDED]


def embedded_ids[T: bpy.types.ID](block: bpy.types.ID, kind: type[T], /) -> Iterator[T]:
    """Yields embedded IDs of the requested type from the owner."""
    return (child for prop in _embedded_properties(type(block)) if isinstance(child := getattr(block, prop.identifier), kind) and child.is_embedded_data)


@cache
def _embedded_properties(kind: type[bpy.types.ID], /) -> tuple[bpy.types.PointerProperty, ...]:
    return tuple(
        prop
        for prop in kind.bl_rna.properties
        if isinstance(prop, bpy.types.PointerProperty) and prop.is_readonly and prop.identifier not in bpy.types.ID.bl_rna.properties and issubclass(type(prop.fixed_type), bpy.types.ID)
    )


def embedding_id(block: bpy.types.ID, /, *, data: bpy.types.BlendData | None = None) -> Option[bpy.types.ID]:
    """Returns the owning block of an embedded ID, or the original block for ordinary IDs."""
    return option.of_optional(embedding(block.original or block, bpy.data if data is None else data)).map(lambda found: found[0])


def embedding(block: bpy.types.ID, data: bpy.types.BlendData, /) -> tuple[bpy.types.ID, bpy.types.PointerProperty | None] | None:
    """Finds the data-block an embedded one belongs to and the member that holds it, an ordinary one being its own."""
    if not block.is_embedded_data:
        return block, None
    return next(
        (
            (root, prop)
            for kind, collection in ID_COLLECTIONS.items()
            if issubclass(kind, bpy.types.ID)
            for prop in _embedded_properties(kind)
            if isinstance(block, type(prop.fixed_type))
            for root in getattr(data, collection)
            if getattr(root, prop.identifier) == block
        ),
        None,
    )


def node_trees(data: bpy.types.BlendData, /) -> tuple[bpy.types.NodeTree, ...]:
    """Returns standalone and embedded node trees once."""
    return tuple(dict.fromkeys(chain(data.node_groups, (tree for block in data.all_ids for tree in embedded_ids(block, bpy.types.NodeTree)))))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ID_COLLECTIONS", "IdName", "IdReference", "collection_name", "embedded_ids", "embedding_id", "node_trees"]
