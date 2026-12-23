"""Session handles, BlendData collections, embedded node-tree owners, and native ID operations."""

from collections.abc import Iterable, Iterator, Mapping, MutableMapping
from functools import cache, partial
from itertools import chain
from types import MappingProxyType
from typing import Final, Literal, Self

import bpy
from expression import NOTHING, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.datablocks.errors import HostReason
from rasm.records.faults import Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

STORES: Final[Mapping[type, str]] = MappingProxyType({type(prop.fixed_type): prop.identifier for prop in bpy.types.BlendData.bl_rna.properties if isinstance(prop, bpy.types.CollectionProperty)})

# --- [TYPES] ----------------------------------------------------------------------------

type RenameMode = Literal["NEVER", "ALWAYS", "SAME_ROOT"]
type RenameResult = Literal["UNCHANGED", "UNCHANGED_COLLISION", "RENAMED_NO_COLLISION", "RENAMED_COLLISION_ADJUSTED", "RENAMED_COLLISION_FORCED"]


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


class Handle[T: bpy.types.ID](msgspec.Struct, frozen=True, kw_only=True):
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


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def collection_name(kind: type[bpy.types.ID]) -> str:
    """Returns BlendData collection name for kind's nearest MRO type."""
    return next(STORES[parent] for parent in kind.__mro__ if parent in STORES)


def projected[T: bpy.types.ID](handle: Handle[T], root: bpy.types.ID, /) -> T | None:
    value = getattr(root, handle.owner[1].identifier) if handle.owner is not None else root
    return value if isinstance(value, handle.kind) else None


def retained[T: bpy.types.ID, V](values: MutableMapping[Handle[T], V], originals: Iterable[bpy.types.ID], /) -> dict[Handle[T], T]:
    """Removes absent entries and returns their live originals from one native ID join."""
    indexed = {block.session_uid: block for block in originals} if values else {}
    live = {handle: block for handle in values if (root := indexed.get(handle.uid)) is not None and (block := projected(handle, root)) is not None}
    seq.iter(values.__delitem__)(values.keys() - live.keys())
    return live


def embedded_tree(block: bpy.types.ID) -> Option[bpy.types.NodeTree]:
    """Returns block's embedded node tree."""
    return option.of_optional(next(embedded(block, bpy.types.NodeTree), None))


def embedded[T: bpy.types.ID](block: bpy.types.ID, kind: type[T], /) -> Iterator[T]:
    """Yields embedded IDs of the requested type from the owner."""
    return (child for prop in _embedded_properties(type(block)) if isinstance(child := getattr(block, prop.identifier), kind) and child.is_embedded_data)


@cache
def _embedded_properties(kind: type[bpy.types.ID], /) -> tuple[bpy.types.PointerProperty, ...]:
    return tuple(
        prop
        for prop in kind.bl_rna.properties
        if isinstance(prop, bpy.types.PointerProperty) and prop.is_readonly and prop.identifier not in bpy.types.ID.bl_rna.properties and issubclass(type(prop.fixed_type), bpy.types.ID)
    )


def holder(block: bpy.types.ID, /, *, data: bpy.types.BlendData | None = None) -> Option[bpy.types.ID]:
    """Returns the owning block of an embedded ID, or the original block for ordinary IDs."""
    return option.of_optional(location(block.original or block, bpy.data if data is None else data)).map(lambda address: address[0])


def location(block: bpy.types.ID, data: bpy.types.BlendData, /) -> tuple[bpy.types.ID, bpy.types.PointerProperty | None] | None:
    if block.is_embedded_data:
        return next(
            (
                (root, prop)
                for kind, collection in STORES.items()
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
    return tuple(dict.fromkeys(chain(data.node_groups, (tree for block in data.all_ids for tree in embedded(block, bpy.types.NodeTree)))))


def renamed(block: bpy.types.ID, name: str, /, *, mode: RenameMode = "NEVER") -> Outcome[RenameResult]:
    """Renames an ID using `ID.rename(..., mode=...)`, returning the host collision status."""
    return catch(block.rename, exception=RuntimeError)(name, mode=mode).map_error(partial(Fault.of, HostReason.REFUSED, block))


def pack_linked_hierarchy(root: bpy.types.ID, /) -> Outcome[bpy.types.ID]:
    """Packs a linked ID and its linked dependency hierarchy in place via `bpy.data.pack_linked_ids_hierarchy`."""
    return (
        catch(bpy.data.pack_linked_ids_hierarchy, exception=RuntimeError)(root)
        .map_error(partial(Fault.of, HostReason.REFUSED, root))
        .bind(lambda packed: option.of_optional(packed).to_result_with(lambda: Fault.of(Reason.ABSENT, root, member="pack_linked_ids_hierarchy")))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["STORES", "Handle", "IdName", "RenameMode", "RenameResult", "collection_name", "embedded", "embedded_tree", "holder", "node_trees", "pack_linked_hierarchy", "renamed", "retained"]
