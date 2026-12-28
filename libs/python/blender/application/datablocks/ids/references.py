"""Data-blocks named past the moment they are read: by session identity, by name and library, and through the data-block that embeds them."""

from collections.abc import Iterable, Iterator, Mapping
from functools import cache, partial
from itertools import chain
from types import MappingProxyType
from typing import Final, Self

import bpy
from expression import NOTHING, Option, option, Some
import msgspec

from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

ID_COLLECTIONS: Final[Mapping[type, str]] = MappingProxyType({
    type(prop.fixed_type): prop.identifier for prop in bpy.types.BlendData.bl_rna.properties if isinstance(prop, bpy.types.CollectionProperty)
})

# --- [TYPES] ----------------------------------------------------------------------------


class IdName(msgspec.Struct, frozen=True, kw_only=True):
    """Name of a data-block and the file of the library it is linked from, the text a stored record keeps."""

    name: str
    library: str | None = None

    @classmethod
    def of(cls, block: bpy.types.ID) -> Self:
        """Returns block name with library path when linked."""
        library = block.library
        return cls(name=block.name, library=library.filepath if library is not None else None)

    def resolve[T: bpy.types.ID](self, kind: type[T], *, data: bpy.types.BlendData | None = None) -> Option[T]:
        """Finds the named data-block by its type and library, one packed into this file included."""
        collection = getattr(bpy.data if data is None else data, collection_name(kind))
        held = collection.get((self.name, self.library))
        packed = (block for block in collection if self.library is not None and block.is_linked_packed and self == IdName.of(block))
        return Some(found) if isinstance(found := held if held is not None else next(packed, None), kind) else NOTHING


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
        root, member = _location(original, bpy.data if data is None else data) or (original, None)
        uid, name = _address(root)
        return cls(kind=type(block), uid=uid, name=name, owner=(type(root), member) if member is not None else None)

    def resolve(self, *, data: bpy.types.BlendData | None = None) -> Outcome[T]:
        """Returns the data-block this names now, an absent fault once it is removed."""
        roots = getattr(bpy.data if data is None else data, _collection(self))
        named = (root for root in roots if (root.session_uid == self.uid if self.name is None else _address(root) == (self.uid, self.name)))
        return option.of_optional(next(filter(None, map(partial(_projected, self), named)), None)).to_result_with(partial(Fault.of, Reason.ABSENT, self.kind, member=self.name or self.uid))

    @staticmethod
    def live[B: bpy.types.ID](references: "Iterable[IdReference[B]]", *, data: bpy.types.BlendData | None = None) -> "dict[IdReference[B], B]":
        """Returns the data-block each reference names now, removed ones left out, reading every collection once."""
        database, held = bpy.data if data is None else data, tuple(references)
        roots = {(name, *_address(root)): root for name in dict.fromkeys(map(_collection, held)) for root in getattr(database, name)}
        found = ((reference, roots.get((_collection(reference), reference.uid, reference.name))) for reference in held)
        return {reference: block for reference, root in found if root is not None and (block := _projected(reference, root)) is not None}


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def collection_name(kind: type[bpy.types.ID]) -> str:
    """Returns BlendData collection name for kind's nearest MRO type."""
    return next(ID_COLLECTIONS[parent] for parent in kind.__mro__ if parent in ID_COLLECTIONS)


def _collection[T: bpy.types.ID](reference: IdReference[T], /) -> str:
    return collection_name(reference.owner[0] if reference.owner is not None else reference.kind)


def _projected[T: bpy.types.ID](reference: IdReference[T], root: bpy.types.ID, /) -> T | None:
    value = getattr(root, reference.owner[1].identifier) if reference.owner is not None else root
    return value if isinstance(value, reference.kind) else None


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
    return option.of_optional(_location(block.original or block, bpy.data if data is None else data)).map(lambda address: address[0])


def _location(block: bpy.types.ID, data: bpy.types.BlendData, /) -> tuple[bpy.types.ID, bpy.types.PointerProperty | None] | None:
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
