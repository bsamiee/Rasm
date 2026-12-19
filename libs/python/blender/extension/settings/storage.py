"""MessagePack record storage in Blender ID properties with data-block references."""

from collections.abc import Callable
from functools import lru_cache, partial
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
    """MessagePack record with ID references under one ID property key, memoizing immutable reference-free decodes by `(owner.session_uid, raw_bytes)`."""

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
        decoder = self.decoder

        def extended(references: IDPropertyGroup, code: int, data: memoryview) -> object:
            if code == self.reference_code:
                return references.get(bytes(data).decode())
            hook = decoder.ext_hook
            return msgspec.msgpack.Ext(code, data) if hook is None else hook(code, data)

        def decoded(kind: type, value: object) -> object:
            match value, decoder.dec_hook:
                case _, _ if isinstance(value, kind):
                    return value
                case _, hook if hook is not None:
                    return hook(kind, value)
                case _:
                    return refused_type(kind)

        def unpacked(references: IDPropertyGroup, data: bytes) -> Outcome[T]:
            try:
                match bool(references), decoder.dec_hook, decoder.ext_hook:
                    case False, None, None:
                        return Ok(decode_cached(decoder, owner_uid(host), data))
                    case False, _, _:
                        return Ok(decoder.decode(data))
                    case _:
                        referenced = msgspec.msgpack.Decoder(decoder.type, strict=decoder.strict, dec_hook=decoded, ext_hook=partial(extended, references))
                        return Ok(referenced.decode(data))
            except msgspec.DecodeError as error:
                return Error(Fault.of(Reason.OUTSIDE, host, error, member=self.name))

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


def owner_uid(host: Holder, /) -> int:
    """Returns the owning data-block's `session_uid` for cache keying without `as_pointer()`."""
    match host:
        case bpy.types.ID():
            return host.session_uid
        case bpy.types.bpy_struct(id_data=bpy.types.ID() as owner):
            return owner.session_uid
        case _:
            return 0


@lru_cache(maxsize=512)
def decode_cached[T](decoder: msgspec.msgpack.Decoder[T], _owner_uid_key: int, data: bytes) -> T:
    """Decodes an immutable reference-free MessagePack record once per `(decoder, owner_uid, raw_bytes)`."""
    return decoder.decode(data)


def refused_type(kind: type) -> Never:
    """Raises the type error msgspec reports as a validation error at decode and an unsupported type at encode."""
    raise TypeError(kind)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Host", "Stored"]
