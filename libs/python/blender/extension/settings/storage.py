"""MessagePack record storage in Blender ID properties with data-block references."""

from collections.abc import Callable
from functools import partial
from typing import ClassVar, Never

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
from idprop.types import IDPropertyGroup
import msgspec

from rasm.records.faults import Fault, joined, Outcome, Reason, typed

from ..data.lifecycle.identity import Identity, Key
from ..errors import HostReason

# --- [MODELS] ---------------------------------------------------------------------------


type Host = bpy.types.ID | bpy.types.Node | bpy.types.ViewLayer
type Holder = Host | bpy.types.PropertyGroup


class Stored[T](msgspec.Struct, frozen=True, kw_only=True):
    """MessagePack record with native ID references under one ID property key."""

    reference_code: ClassVar[int] = 0
    data_key: ClassVar[str] = ".data"
    references_key: ClassVar[str] = ".references"
    name: str
    decoder: msgspec.msgpack.Decoder[T]
    enc_hook: Option[Callable[[object], object]] = NOTHING

    @staticmethod
    def keyed[V](identity: Identity, key: Key, decoder: msgspec.msgpack.Decoder[V], /, *, enc_hook: Option[Callable[[object], object]] = NOTHING) -> "Stored[V]":
        """Returns the store under the extension's identifier of key."""
        return Stored(name=identity.identifier(key), decoder=decoder, enc_hook=enc_hook)

    def read(self, host: Holder) -> Outcome[Option[T]]:
        """Decodes the stored value, returning Nothing until a record is written."""

        def unpacked(references: IDPropertyGroup, data: bytes) -> Outcome[T]:
            decoder = self.decoder

            def extended(code: int, data: memoryview) -> object:
                match code:
                    case self.reference_code:
                        return references.get(bytes(data).decode())
                    case _:
                        hook = decoder.ext_hook
                        return msgspec.msgpack.Ext(code, data) if hook is None else hook(code, data)

            def decoded(kind: type, value: object) -> object:
                match decoder.dec_hook:
                    case _ if isinstance(value, kind):
                        return value
                    case None:
                        return refused_type(kind)
                    case hook:
                        return hook(kind, value)

            unpack = msgspec.msgpack.Decoder(decoder.type, strict=decoder.strict, dec_hook=decoded, ext_hook=extended) if bool(references) else decoder
            return catch(unpack.decode, exception=msgspec.DecodeError)(data).map_error(partial(Fault.of, Reason.OUTSIDE, host, member=self.name))

        def found(held: IDPropertyGroup) -> Outcome[T]:
            return joined(unpacked, typed(IDPropertyGroup, self.name, held.get(self.references_key)), typed(bytes, self.name, held.get(self.data_key)))

        return self._on(host, lambda owner, name: owner.get(name)).bind(
            lambda held: option.of_optional(held).map(lambda value: typed(IDPropertyGroup, self.name, value).bind(found).map(Some)).default_value(Ok(NOTHING))
        )

    def write(self, host: Holder, record: T) -> Outcome[None]:
        """Encodes a record and replaces the ID property in one native write."""
        references: dict[bpy.types.ID, str] = {}

        def encoded(value: object) -> object:
            match value:
                case bpy.types.ID():
                    return msgspec.msgpack.Ext(self.reference_code, references.setdefault(value, str(len(references))).encode())
                case _:
                    return self.enc_hook.map(lambda hook: hook(value)).default_with(lambda: refused_type(type(value)))

        def stored(data: bytes) -> Outcome[None]:
            group = {self.data_key: data, self.references_key: {index: block for block, index in references.items()}}
            return self._on(host, lambda owner, name: owner.__setitem__(name, group))

        return catch(msgspec.msgpack.encode, exception=TypeError)(record, enc_hook=encoded, order="deterministic").map_error(partial(Fault.of, HostReason.REFUSED, host, member=self.name)).bind(stored)

    def removed(self, host: Holder) -> Outcome[bool]:
        """Removes the record, returning whether it existed."""
        return self._on(host, lambda owner, name: owner.pop(name, None) is not None)

    def _on[V](self, host: Holder, operation: Callable[[Holder, str], V], /) -> Outcome[V]:
        try:
            return Ok(operation(host, self.name))
        except (TypeError, ReferenceError) as error:
            return Error(Fault.of(HostReason.REFUSED, host, error, member=self.name))


def refused_type(kind: type) -> Never:
    """Raises the type error msgspec reports as a validation error at decode and an unsupported type at encode."""
    raise TypeError(kind)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Host", "Stored"]
