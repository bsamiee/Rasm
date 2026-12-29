"""Data-blocks an extension owns, tagged so later calls and saved files find them again."""

from collections import Counter
from collections.abc import Callable, Iterator, Mapping
from contextlib import ExitStack
from enum import auto, Enum
import hashlib
from itertools import chain, filterfalse
from typing import Protocol, runtime_checkable, Self, TypedDict, Unpack
from uuid import uuid4

import bpy
from expression import NOTHING, Ok, Option, option, Some, try_downcast
from idprop.types import IDPropertyGroup
import msgspec

from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.ids.blocks import build_id, hierarchy_members, remove_ids
from rasm.datablocks.ids.references import collection_name
from rasm.records.faults import accumulated, completed, Fault, Outcome, present
from rasm.records.fields import Identifier
from rasm.records.hashes import ContentHash
from rasm.records.transactions import commit

# --- [TYPES] ----------------------------------------------------------------------------


class Persistence(Enum):
    """What a saved file keeps of an owned data-block: nothing, the block while it has users, or the block always through a fake user.

    The tag of a linked data-block or an override is a user of it, so the file keeps one that nothing else uses until `Ownership.remove` takes the unused.
    """

    RUNTIME = auto()
    USED = auto()
    FAKE_USER = auto()


class _Origin(TypedDict, total=False):
    """What tells the data-blocks of one purpose apart: the data-block each serves, the hash of its content, and a number."""

    source: bpy.types.ID | None
    content: ContentHash | None
    slot: int | None


class OwnershipTag(msgspec.Struct, frozen=True, kw_only=True):
    """Purpose, source, content, and slot of an owned data-block or node.

    A local data-block and a node hold their tag in a custom property, which a copy takes along.
    Blender builds a linked data-block and an override again whenever their library loads, without custom properties the library lacks.
    Their tags are on a hidden collection of this file, beside a pointer that follows renames, resyncs and a change to local data.
    """

    key: Identifier
    source: bpy.types.ID | None = None
    content: ContentHash | None = None
    slot: int | None = None

    @classmethod
    def read(cls, namespace: str, holder: bpy.types.ID | bpy.types.Node, /, *, data: bpy.types.BlendData | None = None) -> Option[Self]:
        """Reads the namespace's tag, the one this file keeps before one the holder's library saved. A tag without a key yields Nothing, and a field of another type stays empty."""
        kept = _LibraryTags(bpy.data if data is None else data, namespace).find(holder) if isinstance(holder, bpy.types.ID) else None
        return cls._decoded(bpy_call(holder, lambda: holder.get(namespace)).default_value(None) if kept is None else kept[1])

    def write(self, namespace: str, holder: bpy.types.ID | bpy.types.Node, /, *, data: bpy.types.BlendData | None = None) -> Outcome[None]:
        """Writes the tag where it lasts as long as its holder does."""
        fields = {name: value for name, value in msgspec.structs.asdict(self).items() if value is not None}

        def written() -> None:
            if isinstance(holder, bpy.types.ID):
                kept = _LibraryTags(bpy.data if data is None else data, namespace)
                if _reloads(holder):
                    kept.keep(holder, fields)
                    return
                kept.drop(holder)
            holder[namespace] = fields

        return bpy_call(holder, written)

    @classmethod
    def local[T: bpy.types.ID](cls, data: bpy.types.BlendData, namespace: str, kind: type[T], /) -> Iterator[tuple[T, Self]]:
        """Yields the tagged data-blocks of a kind this file owns, local ones in collection order, then those whose tag the file keeps for them."""
        kept = {block: entry for block, (_, entry) in _LibraryTags(data, namespace).entries().items() if isinstance(block, kind)}
        own = ((block, block.get(namespace)) for block in getattr(data, collection_name(kind)) if isinstance(block, kind) and block not in kept and not _reloads(block))
        return ((block, tag) for block, held in chain(own, kept.items()) for tag in cls._decoded(held).to_list())

    @classmethod
    def _decoded(cls, held: object, /) -> Option[Self]:
        if not isinstance(held, IDPropertyGroup) or not isinstance(key := held.get("key"), str):
            return NOTHING
        return Some(cls(key=key, source=try_downcast(bpy.types.ID, held.get("source")), content=try_downcast(bytes, held.get("content")), slot=try_downcast(int, held.get("slot"))))


class _LibraryTags(msgspec.Struct, frozen=True):
    """Tags of linked data-blocks and overrides, each a custom property of a hidden collection beside a pointer to its data-block.

    A property is found by its name at once, where a script would read every one to find a data-block.
    """

    data: bpy.types.BlendData
    namespace: str

    @property
    def name(self) -> str:
        return f".{property_identifier(self.namespace, 'library_tags')}"

    @property
    def store(self) -> bpy.types.Collection | None:
        return self.data.collections.get((self.name, None))

    @staticmethod
    def address(holder: bpy.types.ID, /) -> str:
        """Returns the property a tag is kept under, short whatever the name of the data-block."""
        return hashlib.blake2b(f"{holder.id_type} {holder.name_full}".encode(), digest_size=16).hexdigest()

    def entries(self) -> dict[bpy.types.ID, tuple[str, IDPropertyGroup]]:
        """Reads every tag, with the property it is kept under."""
        held = () if (store := self.store) is None else store.items()
        return {block: (name, entry) for name, entry in held if isinstance(entry, IDPropertyGroup) and isinstance(block := entry.get("block"), bpy.types.ID)}

    def find(self, holder: bpy.types.ID, /) -> tuple[str, IDPropertyGroup] | None:
        """Finds the tag of one data-block under its name, and among all of them once it or its library was renamed."""
        if (store := self.store) is None:
            return None
        match store.get(name := self.address(holder)):
            case IDPropertyGroup() as entry if entry.get("block") == holder:
                return name, entry
            case _:
                return self.entries().get(holder) if store.user_of_id(holder) else None

    def keep(self, holder: bpy.types.ID, fields: Mapping[str, object], /) -> None:
        """Writes the tag of one data-block and no other, beside one kept under its name for a data-block that had the name before."""
        self.drop(holder)
        if (store := self.store) is None:
            store = self.data.collections.new(self.name)
            store.use_fake_user = True
        there = store.get(name := self.address(holder))
        store[uuid4().hex if isinstance(there, IDPropertyGroup) and there.get("block") is not None else name] = {**fields, "block": holder}

    def drop(self, holder: bpy.types.ID, /) -> None:
        if (store := self.store) is not None and (kept := self.find(holder)) is not None:
            del store[kept[0]]

    def prune(self) -> None:
        """Drops the tags of data-blocks that are gone, and the collection with the last one."""
        if (store := self.store) is None:
            return
        kept = frozenset(name for name, _ in self.entries().values())
        for name in tuple(filterfalse(kept.__contains__, store.keys())):
            del store[name]
        if not kept:
            self.data.collections.remove(store)


@runtime_checkable
class OwnedIds(Protocol):
    """An `Ownership` of any ID type, for import handlers, ID discovery and a product that removes everything it made."""

    @property
    def kind(self) -> type[bpy.types.ID]:
        """Data-block type."""
        ...

    @property
    def key(self) -> Identifier:
        """Purpose recorded in the data-block's tag."""
        ...

    @property
    def persistence(self) -> Persistence:
        """What a saved file keeps of the data-blocks."""
        ...

    @property
    def single(self) -> bool:
        """Merge imported duplicates of a tag."""
        ...

    def blocks(self, namespace: str, /, *, source: bpy.types.ID | None = None, data: bpy.types.BlendData | None = None) -> tuple[tuple[bpy.types.ID, OwnershipTag], ...]:
        """Data-blocks of this purpose, those made for the source alone when one is given."""
        ...

    def remove(self, namespace: str, /, *, source: bpy.types.ID | None = None, unused: bool = False, data: bpy.types.BlendData | None = None) -> Outcome[int]:
        """Removes the data-blocks `blocks` lists, only those without users when `unused` is set."""
        ...


class Ownership[T: bpy.types.ID](msgspec.Struct, frozen=True, kw_only=True):
    """The data-blocks of one purpose in a file: found again, made when missing, replaced, and removed without touching anyone else's.

    A `single` ownership holds one data-block for each source, content and slot, which `acquire` reuses. Otherwise each acquisition makes its own.
    """

    kind: type[T]
    key: Identifier
    persistence: Persistence
    single: bool = True

    def blocks(self, namespace: str, /, *, source: bpy.types.ID | None = None, data: bpy.types.BlendData | None = None) -> tuple[tuple[T, OwnershipTag], ...]:
        """Returns the data-blocks of this purpose with their tags, those made for the source alone when one is given.

        One call reads every tag, so a script that looks for many keeps the answer in place of asking `find` for each.
        """
        held = OwnershipTag.local(bpy.data if data is None else data, namespace, self.kind)
        return tuple((block, tag) for block, tag in held if tag.key == self.key and (source is None or tag.source == source))

    def tag(self, namespace: str, holder: bpy.types.ID | bpy.types.Node, /, *, data: bpy.types.BlendData | None = None) -> Option[OwnershipTag]:
        """Returns the holder's tag for this purpose, a linked data-block's included."""
        return OwnershipTag.read(namespace, holder, data=data).filter(lambda tag: tag.key == self.key)

    def find(self, namespace: str, /, *, data: bpy.types.BlendData | None = None, **origin: Unpack[_Origin]) -> Option[T]:
        """Returns the data-block `acquire` would reuse, the first one made when copies share its tag."""
        if not self.single:
            return NOTHING
        wanted = OwnershipTag(key=self.key, **origin)
        held = (block for block, tag in OwnershipTag.local(bpy.data if data is None else data, namespace, self.kind) if tag == wanted)
        return option.of_optional(min(held, key=lambda block: block.session_uid, default=None))

    def acquire(
        self,
        namespace: str,
        build: Callable[[], Outcome[T]],
        /,
        *,
        fill: Callable[[T], Outcome[T]] = Ok,
        scope: ExitStack | None = None,
        data: bpy.types.BlendData | None = None,
        **origin: Unpack[_Origin],
    ) -> Outcome[T]:
        """Returns the data-block held for this origin, else one `build` makes, tagged. `fill` writes either, and its fault or the scope removes a new one."""
        return self.find(namespace, data=data, **origin).map(fill).default_with(lambda: build().bind(lambda block: self.adopt(namespace, block, fill=fill, scope=scope, data=data, **origin)))

    def adopt(
        self, namespace: str, block: T, /, *, fill: Callable[[T], Outcome[T]] = Ok, scope: ExitStack | None = None, data: bpy.types.BlendData | None = None, **origin: Unpack[_Origin]
    ) -> Outcome[T]:
        """Takes a data-block another call made, such as a copy, a linked character or its override, and removes it when `fill` fails or the scope closes."""
        tag = OwnershipTag(key=self.key, **origin)
        return build_id(Ok(block), lambda held: tag.write(namespace, held, data=data).bind(lambda _: self._persist(held)).bind(fill), scope, data=data)

    def _persist(self, block: T, /) -> Outcome[T]:
        runtime, fake_user = self.persistence is Persistence.RUNTIME, self.persistence is Persistence.FAKE_USER

        def persist() -> None:
            if block.is_runtime_data != runtime:
                block.is_runtime_data = runtime
            if block.use_fake_user != fake_user:
                block.use_fake_user = fake_user

        return bpy_call(block, persist).map(lambda _: block)

    def replace(self, namespace: str, successors: Mapping[T, Callable[[], Outcome[T]]], /, *, data: bpy.types.BlendData | None = None) -> Outcome[tuple[T, ...]]:
        """Puts a new data-block in the place of each held one, under its name, tag and users, and removes the held ones, an override with its hierarchy.

        Members of a hierarchy are listed before a remap, as that moves the pointer each has to its root along with the users.

        Returns:
            The new data-blocks in order. A fault leaves every held one as it was.
        """
        database = bpy.data if data is None else data
        leaving = tuple(hierarchy_members(tuple(successors), database))
        kept = _LibraryTags(database, namespace)

        def succeeded(held: T, build: Callable[[], Outcome[T]], tag: OwnershipTag) -> Outcome[T]:
            name, tagged = held.name, kept.find(held) is not None

            def adopted(block: T) -> Outcome[T]:
                return (
                    bpy_call(block, block.rename, name, mode="ALWAYS" if held.library is None else "NEVER")
                    .filter_with(lambda _: block.name == name, lambda _: Fault.of(BlenderReason.TAKEN, name, member=collection_name(self.kind)))
                    .bind(lambda _: Ok(None) if tagged and _reloads(block) else tag.write(namespace, block, data=data))
                    .bind(lambda _: self._persist(block))
                )

            def remapped(block: T) -> Outcome[T]:
                rollback.callback(remove_ids, tuple(hierarchy_members((block,), database)), data=data)
                result = bpy_call(held, held.user_remap, block).map(lambda _: rollback.callback(block.user_remap, held))
                if not tagged and _reloads(block):
                    rollback.callback(kept.drop, block)
                return result.map(lambda _: block)

            rollback.callback(lambda: held.rename(name, mode="ALWAYS") if held.name != name else None)
            return build_id(build(), adopted, rollback, data=data).bind(remapped)

        def replaced(blocks: tuple[T, ...]) -> Outcome[tuple[T, ...]]:
            for block in blocks:
                if not _reloads(block):
                    kept.drop(block)
            return remove_ids((*successors, *leaving), data=data).map(lambda _: blocks)

        with ExitStack() as rollback:
            tags = accumulated(present(held, namespace, self.tag(namespace, held, data=database)) for held in successors)
            made = tags.bind(lambda found: completed(succeeded(held, build, tag) for (held, build), tag in zip(successors.items(), found, strict=True)))
            return commit(made, rollback).bind(replaced)

    def remove(self, namespace: str, /, *, source: bpy.types.ID | None = None, unused: bool = False, data: bpy.types.BlendData | None = None) -> Outcome[int]:
        """Removes the data-blocks `blocks` lists, an override with its hierarchy, only those without users when `unused` is set, and returns how many went."""
        kept = _LibraryTags(bpy.data if data is None else data, namespace)
        entries = kept.entries().values() if unused else ()
        pointers = Counter(pointer for _, entry in entries for pointer in (entry.get("block"), entry.get("source")))
        owned = tuple(block for block, _ in self.blocks(namespace, source=source, data=data) if not unused or block.users == pointers[block])
        return remove_ids(owned, data=data).bind(lambda count: bpy_call(namespace, kept.prune).map(lambda _: count))


# --- [OPERATIONS] -----------------------------------------------------------------------


def property_identifier(namespace: str, key: str, /) -> str:
    """Returns the custom property identifier a key takes within a namespace, the prefix they share for an empty key."""
    return f"{namespace.lower()}_{key}"


def _reloads(holder: bpy.types.ID, /) -> bool:
    """Whether Blender takes the holder's custom properties from a library each time it loads."""
    return holder.library is not None or holder.override_library is not None


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["OwnedIds", "Ownership", "OwnershipTag", "Persistence", "property_identifier"]
