"""O(1) generation-cached session handles, BlendData collections, embedded node-tree owners, and Blender 5.4 ID operations."""

from collections.abc import Iterable, Mapping, MutableMapping
from dataclasses import dataclass, field
from functools import partial
from types import MappingProxyType
from typing import Final, Literal, Self

import bpy
from expression import NOTHING, Option, option, Some, try_downcast
from expression.collections import Block, seq
from expression.extra.result import catch
import msgspec

from rasm.records import Fault, Outcome, Reason

from ...errors import HostReason

# --- [TYPES] ----------------------------------------------------------------------------

type RenameMode = Literal["NEVER", "ALWAYS", "SAME_ROOT"]
type RenameResult = Literal["UNCHANGED", "UNCHANGED_COLLISION", "RENAMED_NO_COLLISION", "RENAMED_COLLISION_ADJUSTED", "RENAMED_COLLISION_FORCED"]

# --- [CONSTANTS] ------------------------------------------------------------------------

STORES: Final[Mapping[type, str]] = MappingProxyType({type(prop.fixed_type): prop.identifier for prop in bpy.types.BlendData.bl_rna.properties if isinstance(prop, bpy.types.CollectionProperty)})
_TREES: Final[Mapping[type, str]] = MappingProxyType({
    type(fixed): tree.identifier
    for prop in bpy.types.BlendData.bl_rna.properties
    if isinstance(prop, bpy.types.CollectionProperty)
    for fixed in option.of_optional(prop.fixed_type).to_list()
    for tree in fixed.properties
    if isinstance(tree, bpy.types.PointerProperty) and tree.is_readonly and issubclass(type(tree.fixed_type), bpy.types.NodeTree)
})
_TREE_STORES: Final[tuple[tuple[str, str], ...]] = tuple((STORES[owner_type], member) for owner_type, member in _TREES.items() if owner_type in STORES)

# --- [SERVICES] -------------------------------------------------------------------------


@dataclass(slots=True)
class _HandleCache:
    """Generation-stamped per-collection session_uid index invalidated on depsgraph, load, undo, and redo events."""

    generation: int = 0
    by_collection: dict[str, tuple[int, int, dict[int, bpy.types.ID]]] = field(default_factory=dict)

    def invalidate(self) -> None:
        """Bumps generation and clears all cached collection maps."""
        self.generation += 1
        self.by_collection.clear()

    def resolve(self, collection_attr: str, uid: int) -> Option[bpy.types.ID]:
        """Resolves a session_uid inside one BlendData collection in O(1) on warm cache, validating liveness against batch removals and undo."""
        store = getattr(bpy.data, collection_attr)
        size = len(store)
        entry = self.by_collection.get(collection_attr)
        if entry is not None:
            gen, cached_size, table = entry
            if gen == self.generation and cached_size == size:
                found = table.get(uid)
                if found is not None and _live_uid(found) == Some(uid):
                    return Some(found)
        rebuilt: dict[int, bpy.types.ID] = {block.session_uid: block for block in store}
        self.by_collection[collection_attr] = (self.generation, size, rebuilt)
        return option.of_optional(rebuilt.get(uid))


_CACHE: Final = _HandleCache()

# --- [MODELS] ---------------------------------------------------------------------------


class IdName(msgspec.Struct, frozen=True, kw_only=True):
    """ID name in local data or linked library."""

    name: str
    library: str | None = None

    @classmethod
    def of(cls, block: bpy.types.ID) -> Self:
        """Returns block name with library path when linked."""
        return cls(name=block.name, library=option.of_optional(block.library).map(lambda library: library.filepath).to_optional())

    def resolve[T: bpy.types.ID](self, kind: type[T]) -> Option[T]:
        """Returns the block of kind under this name and library through the collection's key lookup.

        Args:
            kind: ID class whose `bpy.data` collection holds the block.

        Returns:
            Block of kind, Nothing when absent or of another class.
        """
        return Some(found) if isinstance(found := getattr(bpy.data, collection_name(kind)).get((self.name, self.library)), kind) else NOTHING


class Handle[T: bpy.types.ID](msgspec.Struct, frozen=True, kw_only=True):
    """Session handle of an original ID storing its BlendData collection attribute and session UID for O(1) resolution."""

    kind: type[T]
    uid: int
    collection_attr: str = ""
    embedded: bool = False

    @classmethod
    def of(cls, block: T) -> Self:
        """Returns handle of block's original, an embedded tree naming its holder's collection and session UID."""
        held = option.of_optional(block.original).default_value(block)
        owner = holder(held).default_value(held)
        return cls(kind=type(block), uid=owner.session_uid, collection_attr=collection_name(type(owner)), embedded=held.is_embedded_data)

    def resolve(self: "Handle[T]") -> Outcome[T]:
        """Returns live original in O(1) via the generation-stamped collection cache, absent fault once expired."""
        attr = self.collection_attr or ("" if self.embedded else collection_name(self.kind))
        if attr:
            resolved = _CACHE.resolve(attr, self.uid)
            target = resolved.bind(embedded_tree) if self.embedded else resolved
            return target.filter(lambda block: isinstance(block, self.kind)).map(lambda block: _narrow(self.kind, block)).to_result_with(partial(Fault.of, Reason.ABSENT, self.kind, member=self.uid))
        candidates = (found for store, _ in _TREE_STORES for found in _CACHE.resolve(store, self.uid).bind(embedded_tree).to_list() if isinstance(found, self.kind))
        return option.of_optional(next(candidates, None)).to_result_with(partial(Fault.of, Reason.ABSENT, self.kind, member=self.uid))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CACHE]


def invalidate_handles(*_: object) -> None:
    """Invalidates the generation-stamped handle cache after depsgraph updates, file loads, undo, or redo."""
    _CACHE.invalidate()


# --- [COLLECTIONS]


def collection_name(kind: type[bpy.types.ID]) -> str:
    """Returns BlendData collection name for kind's nearest MRO type."""
    return Block.of_seq(kind.__mro__).choose(lambda parent: option.of_optional(STORES.get(parent))).head()


def retained[T: bpy.types.ID, V](values: MutableMapping[Handle[T], V], originals: Iterable[bpy.types.ID], /) -> dict[Handle[T], T]:
    """Removes absent entries and returns their live originals from one native ID join."""
    live = _joined(values, originals)
    seq.iter(values.__delitem__)(values.keys() - live.keys())
    return live


def embedded_tree(block: bpy.types.ID) -> Option[bpy.types.NodeTree]:
    """Returns block's embedded node tree."""
    return (
        Block
        .of_seq(type(block).__mro__)
        .choose(lambda parent: option.of_optional(_TREES.get(parent)))
        .try_head()
        .bind(lambda member: option.of_optional(try_downcast(bpy.types.NodeTree, getattr(block, member))))
    )


def holder(block: bpy.types.ID) -> Option[bpy.types.ID]:
    """Returns block itself, or the specific BlendData owner collection block embedding it as a node tree."""
    if not block.is_embedded_data:
        return Some(block)
    return option.of_optional(next((owner for store, member in _TREE_STORES for owner in getattr(bpy.data, store) if getattr(owner, member, None) == block), None))


# --- [IDS]


def renamed(block: bpy.types.ID, name: str, /, *, mode: RenameMode = "NEVER") -> Outcome[RenameResult]:
    """Renames an ID using Blender 5.4 `ID.rename(..., mode=...)`, returning the host collision status."""
    return catch(block.rename, exception=RuntimeError)(name, mode=mode).map_error(partial(Fault.of, HostReason.REFUSED, block))


def is_linked_packed(block: bpy.types.ID, /) -> bool:
    """Returns whether an ID is a linked-and-packed library data-block (`ID.is_linked_packed`)."""
    return bool(block.is_linked_packed)


def deep_hash(block: bpy.types.ID, /) -> bytes:
    """Returns the Blender 5.4 deep structural hash bytes of an ID (`ID.deep_hash`)."""
    return bytes(block.deep_hash)


def pack_linked_hierarchy(root: bpy.types.ID, /) -> Outcome[bpy.types.ID]:
    """Packs a linked ID and its linked dependency hierarchy in place via `bpy.data.pack_linked_ids_hierarchy`."""
    return (
        catch(bpy.data.pack_linked_ids_hierarchy, exception=RuntimeError)(root)
        .map_error(partial(Fault.of, HostReason.REFUSED, root))
        .bind(lambda packed: option.of_optional(packed).to_result_with(lambda: Fault.of(Reason.ABSENT, root, member="pack_linked_ids_hierarchy")))
    )


# --- [HELPERS]


def _live_uid(block: bpy.types.ID, /) -> Option[int]:
    """Reads `block.session_uid`, returning Nothing if Blender freed the underlying StructRNA."""
    try:
        return Some(block.session_uid)
    except ReferenceError:
        return NOTHING


def _narrow[T: bpy.types.ID](kind: type[T], block: bpy.types.ID, /) -> T:
    """Narrows a runtime-verified ID instance to `kind`."""
    if isinstance(block, kind):
        return block
    raise TypeError(block)


def _joined[T: bpy.types.ID](handles: Iterable[Handle[T]], originals: Iterable[bpy.types.ID]) -> dict[Handle[T], T]:
    """Joins handles to current originals through one native ID index."""
    held = tuple(handles)
    live = {block.session_uid: block for block in originals} if held else {}

    def reached(handle: Handle[T]) -> Option[bpy.types.ID]:
        found: Option[bpy.types.ID] = option.of_optional(live.get(handle.uid))
        return found.bind(embedded_tree) if handle.embedded else found

    return {handle: block for handle in held for block in reached(handle).to_list() if isinstance(block, handle.kind)}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "STORES",
    "Handle",
    "IdName",
    "RenameMode",
    "RenameResult",
    "collection_name",
    "deep_hash",
    "embedded_tree",
    "holder",
    "invalidate_handles",
    "is_linked_packed",
    "pack_linked_hierarchy",
    "renamed",
    "retained",
]
