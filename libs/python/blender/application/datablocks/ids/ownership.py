"""Data-blocks an extension owns, tagged so later calls and saved files find them again."""

from collections.abc import Callable, Iterator
from contextlib import ExitStack
from enum import auto, Enum
from functools import partial
from typing import Protocol, runtime_checkable, Self, TypedDict, Unpack

import bpy
from expression import Error, NOTHING, Nothing, Ok, Option, option, Some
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
    """Source ID, content hash, and slot telling blocks of one purpose apart."""

    source: Option[bpy.types.ID]
    content: Option[ContentHash]
    slot: Option[int]


class OwnershipTag(msgspec.Struct, frozen=True, kw_only=True):
    """Purpose, source, content, and slot stored in a custom property of an owned ID or node."""

    key: Identifier
    source: Option[bpy.types.ID] = NOTHING
    content: Option[ContentHash] = NOTHING
    slot: Option[int] = NOTHING

    @classmethod
    def read(cls, namespace: str, holder: bpy.types.ID | bpy.types.Node, /) -> Option[Self]:
        """Reads the namespace's tag. A missing or invalid key yields Nothing. Optional fields decode independently."""
        match custom_read(holder, namespace):
            case Ok(idprop.types.IDPropertyGroup() as held):
                return _field(held, "key", Identifier).map(
                    lambda key: cls(key=key, source=_field(held, "source", bpy.types.ID), content=_field(held, "content", ContentHash), slot=_field(held, "slot", int))
                )
            case _:
                return NOTHING

    def write(self, namespace: str, holder: bpy.types.ID | bpy.types.Node, /) -> Outcome[None]:
        """Writes the tag's present fields under the custom property named by the namespace."""
        fields = {name: held for name, value in msgspec.structs.asdict(self).items() for held in (value.to_list() if isinstance(value, Some | Nothing) else (value,))}
        return catch(holder.__setitem__, exception=TypeError)(namespace, fields).map_error(partial(Fault.of, BlenderReason.REFUSED, namespace))

    @classmethod
    def local[T: bpy.types.ID](cls, data: bpy.types.BlendData, namespace: str, kind: type[T], /) -> Iterator[tuple[T, Self]]:
        """Yields tagged local blocks of kind in collection order."""
        return ((block, tag) for block in getattr(data, collection_name(kind)) if isinstance(block, kind) and block.library is None for tag in cls.read(namespace, block).to_list())


@runtime_checkable
class OwnedIds(Protocol):
    """Reads of an `Ownership` of any ID type, for import handlers and ID discovery."""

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
        """Local data-blocks of this purpose, those made for the source alone when one is given."""
        ...


class Ownership[T: bpy.types.ID](msgspec.Struct, frozen=True, kw_only=True):
    """Find, acquire, replace and purge the data-blocks of one purpose."""

    kind: type[T]
    key: Identifier
    persistence: Persistence
    single: bool = True

    def blocks(self, namespace: str, /, *, source: bpy.types.ID | None = None, data: bpy.types.BlendData | None = None) -> tuple[tuple[T, OwnershipTag], ...]:
        """Returns local blocks of this purpose with their tags in collection order, those made for the source alone when one is given."""
        return tuple(
            (block, tag) for block, tag in OwnershipTag.local(bpy.data if data is None else data, namespace, self.kind) if tag.key == self.key and (source is None or tag.source == Some(source))
        )

    def tag(self, namespace: str, holder: bpy.types.ID | bpy.types.Node, /) -> Option[OwnershipTag]:
        """Returns the holder's tag for this purpose, including on linked IDs."""
        return OwnershipTag.read(namespace, holder).filter(lambda tag: tag.key == self.key)

    def find(self, namespace: str, /, *, data: bpy.types.BlendData | None = None, **origin: Unpack[_Origin]) -> Option[T]:
        """Returns the local block with exactly this origin, the one created first when several hold it."""
        wanted = OwnershipTag(key=self.key, **origin)
        return option.of_optional(min((block for block, tag in self.blocks(namespace, data=data) if tag == wanted), key=lambda block: block.session_uid, default=None))

    def reuse(self, namespace: str, /, *, data: bpy.types.BlendData | None = None, **origin: Unpack[_Origin]) -> Option[T]:
        """Returns the block `acquire` would reuse, Nothing where each acquisition makes its own."""
        return self.find(namespace, data=data, **origin) if self.single else NOTHING

    def adopt(
        self, namespace: str, block: T, /, *, filled: Callable[[T], Outcome[T]] = Ok, scope: Option[ExitStack] = NOTHING, data: bpy.types.BlendData | None = None, **origin: Unpack[_Origin]
    ) -> Outcome[T]:
        """Tags and fills a block made elsewhere, removing it on failure or when the scope closes."""
        return self._tagged(namespace, Ok(block), OwnershipTag(key=self.key, **origin), filled, scope, data)

    def acquire(
        self,
        namespace: str,
        build: Callable[[], Outcome[T]],
        /,
        *,
        filled: Callable[[T], Outcome[T]] = Ok,
        scope: Option[ExitStack] = NOTHING,
        data: bpy.types.BlendData | None = None,
        **origin: Unpack[_Origin],
    ) -> Outcome[T]:
        """Fills the block already held for this origin, else builds, tags and fills a new one."""
        return self.reuse(namespace, data=data, **origin).map(filled).default_with(lambda: self._tagged(namespace, build(), OwnershipTag(key=self.key, **origin), filled, scope, data))

    def replace(self, namespace: str, held: T, build: Callable[[], Outcome[T]], /, *, data: bpy.types.BlendData | None = None) -> Outcome[T]:
        """Puts a new block under the held block's name, tag and users, then removes the held one."""
        with ExitStack() as rollback:
            name = held.name

            def restore_name() -> None:
                if held.name != name:
                    held.rename(name, mode="ALWAYS")

            rollback.callback(restore_name)

            def swapped(block: T) -> Outcome[T]:
                previous_name = block.name

                def remapped(_: None) -> Outcome[T]:
                    rollback.callback(block.user_remap, held)
                    return remove_ids((held,), data=data).map(lambda _: block)

                def renamed(status: str) -> Outcome[T]:
                    if status in {"RENAMED_COLLISION_ADJUSTED", "UNCHANGED_COLLISION"}:
                        taken = Fault.of(BlenderReason.TAKEN, name, member=collection_name(type(block)))
                        return commit(rename_id(block, previous_name), rollback).bind(lambda _: Error(taken))
                    return bpy_call(held, held.user_remap, block).bind(remapped)

                return rename_id(block, name, mode="ALWAYS" if held.library is None else "NEVER").bind(renamed)

            tagged = self.tag(namespace, held).to_result_with(lambda: Fault.of(Reason.ABSENT, held, member=namespace))
            replacement = tagged.bind(lambda tag: self._tagged(namespace, build(), tag, Ok, Some(rollback), data)).bind(swapped)
            return commit(replacement, rollback)

    def purge(self, namespace: str, /, *, data: bpy.types.BlendData | None = None) -> Outcome[int]:
        """Removes blocks without users where the file keeps used blocks alone, and returns their count."""
        return remove_ids(tuple(block for block, _ in self.blocks(namespace, data=data) if block.users == 0), data=data) if self.persistence is Persistence.USED else Ok(0)

    def _tagged(self, namespace: str, made: Outcome[T], tag: OwnershipTag, filled: Callable[[T], Outcome[T]], scope: Option[ExitStack], data: bpy.types.BlendData | None, /) -> Outcome[T]:
        def configured(block: T) -> Outcome[T]:
            def keep(_: None) -> Outcome[T]:
                block.is_runtime_data = self.persistence is Persistence.RUNTIME
                block.use_fake_user = self.persistence is Persistence.FAKE_USER
                return filled(block)

            return tag.write(namespace, block).bind(keep)

        return build_id(made, configured, scope, data=data)


# --- [OPERATIONS] -----------------------------------------------------------------------


def property_identifier(namespace: str, key: str, /) -> str:
    """Returns the custom property identifier a key takes within a namespace, the prefix they share for an empty key."""
    return f"{namespace.lower()}_{key}"


def _field[V](held: idprop.types.IDPropertyGroup, name: str, kind: TypeForm[V], /) -> Option[V]:
    """Returns a stored tag field as kind, Nothing for an absent or invalid field."""
    value: object = held.get(name)
    return option.of_optional(value).bind(lambda stored: converted_value(kind, name, stored).to_option())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["OwnedIds", "Ownership", "OwnershipTag", "Persistence", "property_identifier"]
