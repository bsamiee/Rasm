"""What the last edit of a tree declared, kept in the tree so the next edit tells a person's changes from its own.

Keys are any text here, as a node or socket a script took over from a person goes by the name or identifier it had.
"""

from collections.abc import Hashable, Iterable, Mapping
from contextlib import ExitStack
from typing import Literal

import bpy
from expression import Ok, option
from expression.extra.result import catch
import msgspec
import numpy

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.ownership import property_identifier
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct, rna_definition
from rasm.datablocks.rna.values import snapshot_value, Value
from rasm.datablocks.rna.writes import differing
from rasm.records.faults import completed, Outcome
from rasm.records.hashes import ContentHash
from rasm.records.iterables import grouped

# --- [TYPES] ----------------------------------------------------------------------------

type Side = Literal["INPUT", "OUTPUT", "PANEL", "TOGGLE"]
type Wire = tuple[str, str, str, str]


class DeclaredItem(msgspec.Struct, frozen=True, omit_defaults=True):
    """Interface item by side and key, with the identifier Blender gave it, its panel, its members and the curve or ramp drawn in it."""

    side: Side
    key: str
    identifier: str | int = ""
    parent: str | None = None
    members: Mapping[str, Value] = {}
    drawn: ContentHash | None = None

    @property
    def address(self) -> tuple[Side, str]:
        """Side and key, which tell a panel, its checkbox, an input and an output of one key apart."""
        return self.side, self.key


class DeclaredTree(msgspec.Struct, frozen=True, omit_defaults=True):
    """Members, interface items and links of a tree, links by node key and socket identifier, with the hash of the whole declaration."""

    digest: ContentHash | None = None
    members: Mapping[str, Value] = {}
    items: tuple[DeclaredItem, ...] = ()
    links: tuple[Wire, ...] | None = None


class DeclaredNode(msgspec.Struct, frozen=True, omit_defaults=True):
    """Members, frame and socket values of a node by socket identifier, with the hash of its declaration and whether its key came from what it held."""

    digest: ContentHash | None = None
    derived: bool = True
    parent: str | None = None
    members: Mapping[str, Value] = {}
    inputs: Mapping[str, Value] = {}
    outputs: Mapping[str, Value] = {}


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [RECORDS]


def read_declaration[T](holder: bpy.types.ID | bpy.types.Node, namespace: str, form: type[T], /, *, slot: str = "declared") -> T | None:
    """Reads the declaration stored under `namespace` and `slot`. Returns `None` if it is missing or cannot be decoded as `form`."""
    return (
        option
        .of_optional(holder.get(property_identifier(namespace, slot)))
        .bind(lambda held: catch(msgspec.msgpack.Decoder(form).decode, exception=msgspec.DecodeError)(held).to_option())
        .to_optional()
    )


def write_declaration(holder: bpy.types.ID | bpy.types.Node, namespace: str, record: object, rollback: ExitStack | None, /, *, slot: str = "declared") -> Outcome[bool]:
    """Writes a declaration and reports whether it changed. A rollback restores the previous declaration or removes a new one."""
    name, encoded = property_identifier(namespace, slot), msgspec.msgpack.encode(record, enc_hook=numpy.generic.item)
    prior = holder.get(name)

    def restore() -> None:
        match prior:
            case None:
                holder.pop(name, None)
            case _:
                holder[name] = prior

    def stored(_: None) -> bool:
        if rollback is not None:
            rollback.callback(restore)
        return True

    return Ok(False) if encoded == prior else bpy_call(name, holder.__setitem__, name, encoded).map(stored)


# --- [MATCHING]


def matched_items[K: Hashable, T](live: Iterable[tuple[K, T]], requests: Iterable[K], /) -> tuple[T | None, ...]:
    """Matches each request to the next live item with that key in native order."""
    available = {key: iter(items) for key, items in grouped(live).items()}
    return tuple(next(available.get(request, iter(())), None) for request in requests)


# --- [MEMBERS]


def restated(owner: BpyStruct, before: Mapping[str, Value], now: Mapping[str, Value], /) -> dict[str, Value]:
    """Members a declaration writes: those it changes, and those it repeats and no one else has changed since."""
    edited = differing(owner, before)
    return {path: value for path, value in now.items() if path not in edited or before[path] != value}


def withdrawn(owner: BpyStruct, before: Mapping[str, Value], now: Mapping[str, Value], /) -> tuple[str, ...]:
    """Members an earlier declaration wrote and this one leaves open, those someone has changed since left out."""
    dropped = {path: value for path, value in before.items() if path not in now}
    edited = differing(owner, dropped)
    return tuple(path for path in dropped if path not in edited)


def native_defaults(struct: BpyStruct, paths: Iterable[str], /) -> dict[str, Value]:
    """Default Blender declares for each member, those it declares none for left out."""
    properties = rna_definition(struct).properties
    scalars = bpy.types.BoolProperty | bpy.types.EnumProperty | bpy.types.FloatProperty | bpy.types.IntProperty | bpy.types.StringProperty
    return {path: prop.default for path in paths if isinstance(prop := properties.get(path), scalars)}


def writable_members(struct: BpyStruct, /) -> dict[str, Value]:
    """Copies every member that can be written back, the name left out and a choice that stands on no item."""
    return {descriptor.path: snapshot_value(value) for descriptor in Descriptor.saved(struct) if descriptor.valued() for value in descriptor.restorable(struct).to_list()}


def applied_changes(changes: Iterable[Outcome[bool]], /) -> Outcome[bool]:
    """Report whether any member changed after all edits succeed."""
    return completed(changes).map(any)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["read_declaration", "write_declaration"]
