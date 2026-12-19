"""MessagePack record storage in Blender ID properties with data-block references."""

from collections.abc import Callable, Mapping
from functools import lru_cache, partial
from typing import ClassVar

import bpy
from expression import Error, NOTHING, Ok, Option, option, Result, Some
from expression.extra.result import catch
from idprop.types import IDPropertyGroup
import msgspec

from rasm.records.faults import Fault, joined, Outcome, Reason, typed

from ..data.lifecycle.identity import Identity, Key
from ..data.rna.descriptors import custom_read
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
        """Returns decoded value, `Nothing` when absent, hitting the session-UID + raw-bytes cache for pure immutable records."""
        request = f"{host!r}[{self.name!r}]"
        uid = owner_uid(host)

        def decoded(kind: type, value: object) -> object:
            return value if isinstance(value, kind) else option.of_optional(self.decoder.dec_hook).map(lambda hook: hook(kind, value)).default_with(lambda: refused_type(kind))

        def extended(references: IDPropertyGroup, code: int, data: memoryview) -> object:
            hook = self.decoder.ext_hook
            return references.get(bytes(data).decode()) if code == self.reference_code else hook(code, data) if hook is not None else msgspec.msgpack.Ext(code, data)

        def unpacked(references: IDPropertyGroup, data: bytes) -> Outcome[T]:
            @catch(exception=msgspec.DecodeError)
            def read() -> T:
                return (
                    decode_cached(self.decoder, uid, data)
                    if next(iter(references.keys()), None) is None
                    else msgspec.msgpack.Decoder(self.decoder.type, strict=self.decoder.strict, dec_hook=decoded, ext_hook=partial(extended, references)).decode(data)
                )

            return read().map_error(partial(Fault.of, Reason.OUTSIDE, request, member=self.decoder.type))

        def found(held: IDPropertyGroup) -> Outcome[T]:
            return joined(unpacked, typed(IDPropertyGroup, request, held.get(self.references_key)), typed(bytes, request, held.get(self.data_key)))

        return (
            custom_read(host, self.name)
            .map_error(partial(Fault.of, HostReason.REFUSED, request))
            .bind(lambda held: option.of_optional(held).map(lambda value: typed(IDPropertyGroup, request, value).bind(found).map(Some)).default_value(Ok(NOTHING)))
        )

    def write(self, host: Holder, record: T) -> Outcome[None]:
        """Encodes record and replaces its stored group atomically."""
        refused = partial(Fault.of, HostReason.REFUSED, f"{host!r}[{self.name!r}]")
        references: dict[str, bpy.types.ID] = {}

        def encoded(value: object) -> object:
            match value:
                case bpy.types.ID():
                    references[key := str(len(references))] = value
                    return msgspec.msgpack.Ext(self.reference_code, key.encode())
                case _:
                    return self.enc_hook.map(lambda hook: hook(value)).default_with(lambda: refused_type(type(value)))

        return (
            catch(msgspec.msgpack.encode, exception=TypeError)(record, enc_hook=encoded, order="deterministic")
            .map_error(refused)
            .bind(lambda data: id_property(host, self.name, Some({self.data_key: data, self.references_key: references})).map_error(refused))
            .map(lambda _: None)
        )

    def removed(self, host: Holder) -> Outcome[bool]:
        """Removes stored record, returning whether host held one."""
        return id_property(host, self.name, NOTHING).map_error(partial(Fault.of, HostReason.REFUSED, f"{host!r}[{self.name!r}]")).map(lambda found: found is not None)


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


def refused_type(kind: type) -> object:
    """Raises the type error msgspec reports as a validation error at decode and an unsupported type at encode."""
    raise TypeError(kind)


def id_property(host: Holder, name: str, value: Option[Mapping[str, object]]) -> Result[object, TypeError | ReferenceError]:
    """Sets or pops one ID property under a single `try/except (TypeError, ReferenceError)` boundary."""
    try:
        match value:
            case Some(held):
                host[name] = held
                return Ok(held)
            case _:
                return Ok(host.pop(name, None))
    except (TypeError, ReferenceError) as error:
        return Error(error)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Holder", "Host", "Stored"]
