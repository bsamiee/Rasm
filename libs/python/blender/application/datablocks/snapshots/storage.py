"""MessagePack record storage in Blender ID properties with data-block references."""

from collections.abc import Callable
from functools import partial
from typing import ClassVar, get_origin

import bpy
from expression import Error, NOTHING, Ok, Option, Some
from expression.extra.result import catch
from idprop.types import IDPropertyGroup
import msgspec

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.ownership import property_identifier
from rasm.records.faults import combined, Fault, Outcome, Reason, typed
from rasm.records.fields import Identifier

# --- [TYPES] ----------------------------------------------------------------------------

type PropertyOwner = bpy.types.ID | bpy.types.Node | bpy.types.ViewLayer | bpy.types.AddonPreferences


class RecordProperty[T](msgspec.Struct, frozen=True, kw_only=True):
    """Record kept in a custom property as MessagePack, its data-blocks as ID references that follow renames and file loads."""

    reference_code: ClassVar[int] = 0
    data_key: ClassVar[str] = ".data"
    references_key: ClassVar[str] = ".references"
    name: str
    decoder: msgspec.msgpack.Decoder[T]
    enc_hook: Callable[[object], object] | None = None

    @staticmethod
    def of[V](namespace: str, key: Identifier, decoder: msgspec.msgpack.Decoder[V], /, *, enc_hook: Callable[[object], object] | None = None) -> "RecordProperty[V]":
        """Names the custom property a key takes within a namespace."""
        return RecordProperty(name=property_identifier(namespace, key), decoder=decoder, enc_hook=enc_hook)

    def read(self, host: PropertyOwner | bpy.types.PropertyGroup) -> Outcome[Option[T]]:
        """Decodes the stored value, returning Nothing until a record is written."""

        def unpacked(held: IDPropertyGroup) -> Outcome[T]:
            return combined(typed(IDPropertyGroup, self.name, held.get(self.references_key)), typed(bytes, self.name, held.get(self.data_key))).bind(partial(self._decoded, host))

        match self._on(host, lambda owner, name: owner.get(name)):
            case Ok(None):
                return Ok(NOTHING)
            case Ok(value):
                return typed(IDPropertyGroup, self.name, value).bind(unpacked).map(Some)
            case Error() as refused:
                return refused

    def _decoded(self, host: PropertyOwner | bpy.types.PropertyGroup, references: IDPropertyGroup, data: bytes, /) -> Outcome[T]:
        decoder = self.decoder
        extension = decoder.ext_hook if decoder.ext_hook is not None else msgspec.msgpack.Ext
        hook = decoder.dec_hook

        def extended(code: int, payload: memoryview) -> object:
            return references.get(bytes(payload).decode()) if code == self.reference_code else extension(code, payload)

        def decoded(kind: type, value: object) -> object:
            return value if hook is None or isinstance(value, get_origin(kind) or kind) else hook(kind, value)

        unpack = (
            msgspec.msgpack.Decoder(decoder.type, strict=decoder.strict, dec_hook=decoded if hook is not None else None, ext_hook=extended)
            if next(iter(references.keys()), None) is not None
            else decoder
        )
        return catch(unpack.decode, exception=msgspec.DecodeError)(data).map_error(partial(Fault.of, Reason.OUTSIDE, host, member=self.name))

    def write(self, host: PropertyOwner | bpy.types.PropertyGroup, record: T) -> Outcome[None]:
        """Encodes a record and replaces the ID property in one native write."""
        references: dict[bpy.types.ID, str] = {}
        hook = self.enc_hook

        def encoded(value: object) -> object:
            if isinstance(value, bpy.types.ID):
                return msgspec.msgpack.Ext(self.reference_code, references.setdefault(value, str(len(references))).encode())
            if hook is None:
                raise TypeError(type(value))
            return hook(value)

        def stored(data: bytes) -> Outcome[None]:
            group = {self.data_key: data, self.references_key: {index: block for block, index in references.items()}}
            return self._on(host, lambda owner, name: owner.__setitem__(name, group))

        return catch(msgspec.msgpack.encode, exception=TypeError)(record, enc_hook=encoded).map_error(partial(Fault.of, BlenderReason.REFUSED, host, member=self.name)).bind(stored)

    def remove(self, host: PropertyOwner | bpy.types.PropertyGroup) -> Outcome[bool]:
        """Removes the record, returning whether it existed."""
        return self._on(host, lambda owner, name: owner.pop(name, None) is not None)

    def _on[V](self, host: PropertyOwner | bpy.types.PropertyGroup, operation: Callable[[PropertyOwner | bpy.types.PropertyGroup, str], V], /) -> Outcome[V]:
        try:
            return Ok(operation(host, self.name))
        except (TypeError, ReferenceError) as error:
            return Error(Fault.of(BlenderReason.REFUSED, host, error, member=self.name))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PropertyOwner", "RecordProperty"]
