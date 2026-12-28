"""Data-blocks an extension owns, tagged so later calls and saved files find them again."""

from collections.abc import Callable, Iterator, Mapping
from contextlib import ExitStack
from enum import auto, Enum
from functools import partial
from itertools import chain
from typing import Protocol, runtime_checkable, Self, TypedDict, Unpack

import bpy
from expression import NOTHING, Ok, Option, option
from expression.extra.result import catch
import idprop
import msgspec
from typing_extensions import TypeForm

from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.ids.blocks import build_id, remove_ids, rename_id
from rasm.datablocks.ids.references import collection_name
from rasm.datablocks.rna.values import custom_read
from rasm.records.faults import converted_value, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.hashes import ContentHash
from rasm.records.transactions import commit

# --- [TYPES] ----------------------------------------------------------------------------


class Persistence(Enum):
    """What a saved file keeps of an owned data-block: nothing, the block while it has users, or the block always through a fake user."""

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
    Their tags are on a hidden collection of this file, beside a pointer that follows renames and resyncs.
    """

    key: Identifier
    source: bpy.types.ID | None = None
    content: ContentHash | None = None
    slot: int | None = None

    @classmethod
    def read(cls, namespace: str, holder: bpy.types.ID | bpy.types.Node, /) -> Option[Self]:
        """Reads the namespace's tag, the one a library saved where this file has none of its own. A missing or invalid key yields Nothing. Optional fields decode independently."""
        match custom_read(holder, namespace):
            case Ok(own):
                kept = (entry for block, entry in _library_tags(bpy.data, namespace) if block == holder) if _reloads(holder) else iter(())
                return cls._decoded(next(kept, own))
            case _:
                return NOTHING

    def write(self, namespace: str, holder: bpy.types.ID | bpy.types.Node, /, *, data: bpy.types.BlendData | None = None) -> Outcome[None]:
        """Writes the tag where it lasts as long as its holder does."""
        fields = {name: value for name, value in msgspec.structs.asdict(self).items() if value is not None}
        if isinstance(holder, bpy.types.ID) and _reloads(holder):
            return bpy_call(holder, _keep_library_tag, bpy.data if data is None else data, namespace, holder, fields)
        return catch(holder.__setitem__, exception=TypeError)(namespace, fields).map_error(partial(Fault.of, BlenderReason.REFUSED, namespace))

    @classmethod
    def local[T: bpy.types.ID](cls, data: bpy.types.BlendData, namespace: str, kind: type[T], /) -> Iterator[tuple[T, Self]]:
        """Yields the tagged data-blocks of a kind this file owns, local ones in collection order, then the linked ones and overrides tagged here."""
        own = ((block, block.get(namespace)) for block in getattr(data, collection_name(kind)) if isinstance(block, kind) and not _reloads(block))
        kept = ((block, entry) for block, entry in _library_tags(data, namespace) if isinstance(block, kind))
        return ((block, tag) for block, held in chain(own, kept) for tag in cls._decoded(held).to_list())

    @classmethod
    def _decoded(cls, held: object, /) -> Option[Self]:
        match held:
            case idprop.types.IDPropertyGroup() as group:
                return _field(group, "key", Identifier).map(
                    lambda key: cls(
                        key=key, source=_field(group, "source", bpy.types.ID).to_optional(), content=_field(group, "content", ContentHash).to_optional(), slot=_field(group, "slot", int).to_optional()
                    )
                )
            case _:
                return NOTHING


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
        """Returns the data-blocks of this purpose with their tags, those made for the source alone when one is given."""
        held = OwnershipTag.local(bpy.data if data is None else data, namespace, self.kind)
        return tuple((block, tag) for block, tag in held if tag.key == self.key and (source is None or tag.source == source))

    def tag(self, namespace: str, holder: bpy.types.ID | bpy.types.Node, /) -> Option[OwnershipTag]:
        """Returns the holder's tag for this purpose, a linked data-block's included."""
        return OwnershipTag.read(namespace, holder).filter(lambda tag: tag.key == self.key)

    def find(self, namespace: str, /, *, data: bpy.types.BlendData | None = None, **origin: Unpack[_Origin]) -> Option[T]:
        """Returns the data-block `acquire` would reuse, the first one made when copies share its tag."""
        wanted = OwnershipTag(key=self.key, **origin)
        held = (block for block, tag in self.blocks(namespace, data=data) if tag == wanted) if self.single else iter(())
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
        tag, runtime, fake_user = OwnershipTag(key=self.key, **origin), self.persistence is Persistence.RUNTIME, self.persistence is Persistence.FAKE_USER

        def persist() -> None:
            if block.is_runtime_data != runtime:
                block.is_runtime_data = runtime
            if block.use_fake_user != fake_user:
                block.use_fake_user = fake_user

        return build_id(Ok(block), lambda held: tag.write(namespace, held, data=data).bind(lambda _: bpy_call(held, persist)).bind(lambda _: fill(held)), scope, data=data)

    def replace(self, namespace: str, held: T, build: Callable[[], Outcome[T]], /, *, data: bpy.types.BlendData | None = None) -> Outcome[T]:
        """Puts a new data-block in the held one's place, under its name, tag and users, and removes the held one. A fault leaves the held one as it was."""
        name = held.name

        def renamed(block: T) -> Outcome[T]:
            return (
                rename_id(block, name, mode="ALWAYS" if held.library is None else "NEVER")
                .filter_with(lambda _: block.name == name, lambda _: Fault.of(BlenderReason.TAKEN, name, member=collection_name(self.kind)))
                .map(lambda _: block)
            )

        with ExitStack() as rollback:
            rollback.callback(lambda: rename_id(held, name, mode="ALWAYS") if held.name != name else None)
            placed = (
                self
                .tag(namespace, held)
                .to_result_with(lambda: Fault.of(Reason.ABSENT, held, member=namespace))
                .bind(lambda tag: build().bind(lambda block: self.adopt(namespace, block, fill=renamed, scope=rollback, data=data, source=tag.source, content=tag.content, slot=tag.slot)))
                .bind(lambda block: bpy_call(held, held.user_remap, block).map(lambda _: block))
            )
            return commit(placed, rollback).bind(lambda block: remove_ids((held,), data=data).map(lambda _: block))

    def remove(self, namespace: str, /, *, source: bpy.types.ID | None = None, unused: bool = False, data: bpy.types.BlendData | None = None) -> Outcome[int]:
        """Removes the data-blocks `blocks` lists, an override with its hierarchy, only those without users when `unused` is set, and returns how many went."""
        database = bpy.data if data is None else data
        stores = tuple(store for store, _ in _tag_collections(database, namespace))

        def emptied(count: int) -> Outcome[int]:
            return remove_ids(stores if next(_library_tags(database, namespace), None) is None else (), data=data).map(lambda _: count)

        owned = tuple(block for block, _ in self.blocks(namespace, source=source, data=data) if not unused or block.users == sum(store.user_of_id(block) for store in stores))
        roots = frozenset(block for block in owned if block.override_library is not None)
        members = (block for block in (database.all_ids if roots else ()) if (override := block.override_library) is not None and override.hierarchy_root in roots)
        return remove_ids((*owned, *members), data=data).bind(emptied)


# --- [OPERATIONS] -----------------------------------------------------------------------


def property_identifier(namespace: str, key: str, /) -> str:
    """Returns the custom property identifier a key takes within a namespace, the prefix they share for an empty key."""
    return f"{namespace.lower()}_{key}"


def _field[V](held: idprop.types.IDPropertyGroup, name: str, kind: TypeForm[V], /) -> Option[V]:
    """Returns a stored tag field as kind, Nothing for an absent or invalid field."""
    value: object = held.get(name)
    return option.of_optional(value).bind(lambda stored: converted_value(kind, name, stored).to_option())


# --- [LIBRARY_DATA]


def _reloads(holder: bpy.types.ID | bpy.types.Node, /) -> bool:
    """Whether Blender takes the holder's custom properties from a library each time it loads."""
    return isinstance(holder, bpy.types.ID) and (holder.library is not None or holder.override_library is not None)


def _tag_collections(data: bpy.types.BlendData, namespace: str, /) -> Iterator[tuple[bpy.types.Collection, idprop.types.IDPropertyGroup]]:
    identifier = property_identifier(namespace, "library_tags")
    return ((store, entries) for store in data.collections if not _reloads(store) and isinstance(entries := store.get(identifier), idprop.types.IDPropertyGroup))


def _library_tags(data: bpy.types.BlendData, namespace: str, /) -> Iterator[tuple[bpy.types.ID, idprop.types.IDPropertyGroup]]:
    return (
        (block, entry)
        for _, entries in _tag_collections(data, namespace)
        for entry in entries.values()
        if isinstance(entry, idprop.types.IDPropertyGroup) and isinstance(block := entry.get("block"), bpy.types.ID)
    )


def _keep_library_tag(data: bpy.types.BlendData, namespace: str, holder: bpy.types.ID, fields: Mapping[str, object], /) -> None:
    store = next((held for held, _ in _tag_collections(data, namespace)), None)
    entries = (*(entry.to_dict() for block, entry in _library_tags(data, namespace) if block != holder), {**fields, "block": holder})
    if store is None:
        store = data.collections.new(f".{namespace}")
        store.use_fake_user = True
    store[property_identifier(namespace, "library_tags")] = {str(index): entry for index, entry in enumerate(entries)}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["OwnedIds", "Ownership", "OwnershipTag", "Persistence", "property_identifier"]
