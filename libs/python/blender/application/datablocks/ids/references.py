"""ID references by session UID or name, `BlendData` collections, and IDs embedded in others."""

from collections.abc import Iterable, Iterator, Mapping, MutableMapping
from functools import cache, partial
from itertools import chain
from types import MappingProxyType
from typing import Final, Self

import bpy
from expression import NOTHING, Option, option, Some
from expression.collections import seq
import msgspec

from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

ID_COLLECTIONS: Final[Mapping[type, str]] = MappingProxyType({
    type(prop.fixed_type): prop.identifier for prop in bpy.types.BlendData.bl_rna.properties if isinstance(prop, bpy.types.CollectionProperty)
})

# --- [TYPES] ----------------------------------------------------------------------------


class IdName(msgspec.Struct, frozen=True, kw_only=True):
    """ID name in local data or linked library."""

    name: str
    library: str | None = None

    @classmethod
    def of(cls, block: bpy.types.ID) -> Self:
        """Returns block name with library path when linked."""
        library = block.library
        return cls(name=block.name, library=library.filepath if library is not None else None)

    def resolve[T: bpy.types.ID](self, kind: type[T], *, data: bpy.types.BlendData | None = None) -> Option[T]:
        """Find the named data-block by its type and library."""
        database = bpy.data if data is None else data
        return Some(found) if isinstance(found := getattr(database, collection_name(kind)).get((self.name, self.library)), kind) else NOTHING


class IdReference[T: bpy.types.ID](msgspec.Struct, frozen=True, kw_only=True):
    """Original Blender ID addressed by its session UID or by the UID of its embedded tree's owner."""

    kind: type[T]
    uid: int
    owner: tuple[type[bpy.types.ID], bpy.types.PointerProperty] | None = None

    @classmethod
    def of(cls, block: T, *, data: bpy.types.BlendData | None = None) -> Self:
        """Captures the original ID identity. An embedded tree retains the type of its owner."""
        original = block.original or block
        database = bpy.data if data is None else data
        root, member = location(original, database) or (original, None)
        return cls(kind=type(block), uid=root.session_uid, owner=(type(root), member) if member is not None else None)

    def resolve(self, *, data: bpy.types.BlendData | None = None) -> Outcome[T]:
        """Resolves the original in the selected database without retaining the native object."""
        collection = collection_name(self.owner[0] if self.owner is not None else self.kind)
        database = bpy.data if data is None else data
        return option.of_optional(next((projected(self, block) for block in getattr(database, collection) if block.session_uid == self.uid), None)).to_result_with(
            partial(Fault.of, Reason.ABSENT, self.kind, member=self.uid)
        )

    @staticmethod
    def live[B: bpy.types.ID, V](values: "MutableMapping[IdReference[B], V]", ids: Iterable[bpy.types.ID], /) -> "dict[IdReference[B], B]":
        """Removes entries of deleted IDs from a mapping and returns the ID each remaining key names, reading `ids` once."""
        indexed = {block.session_uid: block for block in ids} if values else {}
        held = {reference: block for reference in values if (root := indexed.get(reference.uid)) is not None and (block := projected(reference, root)) is not None}
        seq.iter(values.__delitem__)(values.keys() - held.keys())
        return held


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def collection_name(kind: type[bpy.types.ID]) -> str:
    """Returns BlendData collection name for kind's nearest MRO type."""
    return next(ID_COLLECTIONS[parent] for parent in kind.__mro__ if parent in ID_COLLECTIONS)


def projected[T: bpy.types.ID](reference: IdReference[T], root: bpy.types.ID, /) -> T | None:
    value = getattr(root, reference.owner[1].identifier) if reference.owner is not None else root
    return value if isinstance(value, reference.kind) else None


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
    return option.of_optional(location(block.original or block, bpy.data if data is None else data)).map(lambda address: address[0])


def location(block: bpy.types.ID, data: bpy.types.BlendData, /) -> tuple[bpy.types.ID, bpy.types.PointerProperty | None] | None:
    if block.is_embedded_data:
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
    return block, None


def node_trees(data: bpy.types.BlendData, /) -> tuple[bpy.types.NodeTree, ...]:
    """Returns standalone and embedded node trees once."""
    return tuple(dict.fromkeys(chain(data.node_groups, (tree for block in data.all_ids for tree in embedded_ids(block, bpy.types.NodeTree)))))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ID_COLLECTIONS", "IdName", "IdReference", "collection_name", "embedded_ids", "embedding_id", "node_trees"]
