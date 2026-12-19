"""Session handles, BlendData collections, embedded node-tree owners, and native ID operations."""

from collections.abc import Iterable, Mapping, MutableMapping
from functools import partial
from types import MappingProxyType
from typing import Final, Literal, Self

import bpy
from expression import NOTHING, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.records.faults import Fault, Outcome, Reason

from ...errors import HostReason

# --- [TYPES] ----------------------------------------------------------------------------

type RenameMode = Literal["NEVER", "ALWAYS", "SAME_ROOT"]
type RenameResult = Literal["UNCHANGED", "UNCHANGED_COLLISION", "RENAMED_NO_COLLISION", "RENAMED_COLLISION_ADJUSTED", "RENAMED_COLLISION_FORCED"]

# --- [CONSTANTS] ------------------------------------------------------------------------

STORES: Final[Mapping[type, str]] = MappingProxyType({type(prop.fixed_type): prop.identifier for prop in bpy.types.BlendData.bl_rna.properties if isinstance(prop, bpy.types.CollectionProperty)})
OWNERS: Final[Mapping[type[bpy.types.ID], tuple[bpy.types.PointerProperty, ...]]] = MappingProxyType({
    kind: members
    for kind in STORES
    if issubclass(kind, bpy.types.ID)
    for members in (tuple(prop for prop in kind.bl_rna.properties if isinstance(prop, bpy.types.PointerProperty) and prop.is_readonly and issubclass(type(prop.fixed_type), bpy.types.ID)),)
    if members
})


# --- [MODELS] ---------------------------------------------------------------------------


class IdName(msgspec.Struct, frozen=True, kw_only=True):
    """ID name in local data or linked library."""

    name: str
    library: str | None = None

    @classmethod
    def of(cls, block: bpy.types.ID) -> Self:
        """Returns block name with library path when linked."""
        return cls(name=block.name, library=option.of_optional(block.library).map(lambda library: library.filepath).to_optional())

    def resolve[T: bpy.types.ID](self, kind: type[T], *, data: bpy.types.BlendData | None = None) -> Option[T]:
        """Returns the block of kind under this name and library through the collection's key lookup.

        Args:
            kind: ID class whose native collection holds the block.
            data: Database to search. Defaults to the active file.

        Returns:
            Block of kind, Nothing when absent or of another class.
        """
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
        original = option.of_optional(block.original).default_value(block)
        database = bpy.data if data is None else data
        return (
            contained(original, database)
            .starmap(lambda owner, member: cls(kind=type(block), uid=owner.session_uid, owner=(type(owner), member)))
            .default_with(lambda: cls(kind=type(block), uid=original.session_uid))
        )

    def resolve(self, *, data: bpy.types.BlendData | None = None) -> Outcome[T]:
        """Resolves the original in the selected database without retaining the native object."""
        collection = collection_name(self.owner[0] if self.owner is not None else self.kind)
        database = bpy.data if data is None else data
        found = option.of_optional(next((block for block in getattr(database, collection) if block.session_uid == self.uid), None))
        return found.bind(lambda block: held_id(self, block)).to_result_with(partial(Fault.of, Reason.ABSENT, self.kind, member=self.uid))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [COLLECTIONS]


def collection_name(kind: type[bpy.types.ID]) -> str:
    """Returns BlendData collection name for kind's nearest MRO type."""
    return next(STORES[parent] for parent in kind.__mro__ if parent in STORES)


def retained[T: bpy.types.ID, V](values: MutableMapping[Handle[T], V], originals: Iterable[bpy.types.ID], /) -> dict[Handle[T], T]:
    """Removes absent entries and returns their live originals from one native ID join."""
    live = joined_handles(values, originals)
    seq.iter(values.__delitem__)(values.keys() - live.keys())
    return live


def embedded_tree(block: bpy.types.ID) -> Option[bpy.types.NodeTree]:
    """Returns block's embedded node tree."""
    return option.of_optional(
        next(
            (
                tree
                for kind in type(block).__mro__
                for prop in OWNERS.get(kind, ())
                if issubclass(type(prop.fixed_type), bpy.types.NodeTree)
                if isinstance(tree := getattr(block, prop.identifier), bpy.types.NodeTree) and tree.is_embedded_data
            ),
            None,
        )
    )


def contained(block: bpy.types.ID, data: bpy.types.BlendData, /) -> Option[tuple[bpy.types.ID, bpy.types.PointerProperty]]:
    """Returns the owning block and its native member for embedded IDs."""
    return (
        option.of_optional(
            next(
                (
                    (owner, prop)
                    for kind, props in OWNERS.items()
                    for prop in props
                    if isinstance(block, type(prop.fixed_type))
                    for owner in getattr(data, collection_name(kind))
                    if getattr(owner, prop.identifier) == block
                ),
                None,
            )
        )
        if block.is_embedded_data
        else NOTHING
    )


def holder(block: bpy.types.ID, /, *, data: bpy.types.BlendData | None = None) -> Option[bpy.types.ID]:
    """Returns the owning block of an embedded ID, or the original block for ordinary IDs."""
    return contained(block, bpy.data if data is None else data).map(lambda pair: pair[0]) if block.is_embedded_data else Some(block)


# --- [IDS]


def renamed(block: bpy.types.ID, name: str, /, *, mode: RenameMode = "NEVER") -> Outcome[RenameResult]:
    """Renames an ID using Blender 5.4 `ID.rename(..., mode=...)`, returning the host collision status."""
    return catch(block.rename, exception=RuntimeError)(name, mode=mode).map_error(partial(Fault.of, HostReason.REFUSED, block))


def pack_linked_hierarchy(root: bpy.types.ID, /) -> Outcome[bpy.types.ID]:
    """Packs a linked ID and its linked dependency hierarchy in place via `bpy.data.pack_linked_ids_hierarchy`."""
    return (
        catch(bpy.data.pack_linked_ids_hierarchy, exception=RuntimeError)(root)
        .map_error(partial(Fault.of, HostReason.REFUSED, root))
        .bind(lambda packed: option.of_optional(packed).to_result_with(lambda: Fault.of(Reason.ABSENT, root, member="pack_linked_ids_hierarchy")))
    )


# --- [HELPERS]


def held_id[T: bpy.types.ID](handle: Handle[T], block: bpy.types.ID, /) -> Option[T]:
    """Projects the matching ID from its top-level holder."""
    value = getattr(block, handle.owner[1].identifier) if handle.owner is not None else block
    return Some(value) if isinstance(value, handle.kind) else NOTHING


def joined_handles[T: bpy.types.ID](handles: Iterable[Handle[T]], originals: Iterable[bpy.types.ID]) -> dict[Handle[T], T]:
    """Joins handles to current originals through one native ID index."""
    held = tuple(handles)
    live = {block.session_uid: block for block in originals} if held else {}

    return {handle: block for handle in held for holder in option.of_optional(live.get(handle.uid)).to_list() for block in held_id(handle, holder).to_list()}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["STORES", "Handle", "IdName", "RenameResult", "collection_name", "embedded_tree", "holder", "pack_linked_hierarchy", "renamed", "retained"]
