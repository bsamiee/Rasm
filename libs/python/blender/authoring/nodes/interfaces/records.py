"""Keys, field discovery and decoding of node group records."""

from collections.abc import Mapping
from functools import partial
from itertools import chain, starmap
from types import MemberDescriptorType
from typing import Protocol, runtime_checkable, TypeGuard

from expression import Error, Ok
from expression.extra.result import catch
import msgspec.structs

from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.values import Value
from rasm.nodes.graphs.content import Content
from rasm.nodes.interfaces.menus import MenuItem
from rasm.nodes.interfaces.ports import Socket
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import words

# --- [TYPES] ----------------------------------------------------------------------------


@runtime_checkable
class Socketed(Protocol):
    """Record stating the group sockets its fields take (a stock node's settings) in place of the sockets its field types give."""

    @property
    def sockets(self) -> "tuple[Socket, ...]":
        """Group sockets keyed by field name."""
        ...


# --- [OPERATIONS] -----------------------------------------------------------------------


def item_key(*parts: object) -> Key:
    """Joins key path into item key: field descriptors by name, case classes in snake case, other parts as text."""

    def part(value: object) -> str:
        match value:
            case MemberDescriptorType():
                return value.__name__
            case type():
                return "_".join(word.lower() for word in words(value.__name__))
            case _:
                return str(value)

    return "_".join(map(part, parts))


def decoded[T: msgspec.Struct](record: T, values: Mapping[Key, Value], /, *path: object) -> Outcome[T]:
    """Decodes a record from socket values by field key, a nested record under its field's key, other fields keeping the record's."""

    def held(info: msgspec.inspect.Type, value: Value) -> object:
        match info, value:
            case msgspec.inspect.Metadata(type=inner), _:
                return held(inner, value)
            case msgspec.inspect.EnumType(cls=kind), str(name):
                return MenuItem.member(kind, name).map(lambda member: member.value).default_value(value)
            case _:
                return value

    def rebuilt[S: msgspec.Struct](owner: S, changes: Mapping[str, object]) -> Outcome[S]:
        try:
            return Ok(msgspec.structs.replace(owner, **changes) if changes else owner)
        except (TypeError, ValueError) as error:
            return Error(Fault.of(Reason.INVALID, type(owner), error))

    def updates(owner: msgspec.Struct, names: tuple[str, ...], /) -> Outcome[dict[str, object]]:
        def changed(field: msgspec.structs.FieldInfo, value: object) -> Outcome[tuple[tuple[str, object], ...]]:
            at = item_key(*path, *names, field.name)
            match value:
                case _ if nested_record(value):
                    return updates(value, (*names, field.name)).bind(lambda found: rebuilt(value, found).map(lambda result: ((field.name, result),)) if found else Ok(()))
                case _ if at in values and Socket.of(field.name, field.type).is_some():
                    return (
                        catch(msgspec.convert, exception=msgspec.ValidationError)(held(msgspec.inspect.type_info(field.type), values[at]), field.type)
                        .map_error(partial(Fault.of, Reason.INVALID, type(owner), member=at))
                        .map(lambda found: ((field.name, found),))
                    )
                case _:
                    return Ok(())

        return accumulated(starmap(changed, record_fields(owner))).map(lambda rows: dict(chain.from_iterable(rows)))

    return updates(record, ()).bind(partial(rebuilt, record)) if values else Ok(record)


def record_fields(record: msgspec.Struct, /) -> tuple[tuple[msgspec.structs.FieldInfo, object], ...]:
    """Returns `(field, value)` pairs for a msgspec struct."""
    return tuple((field, getattr(record, field.name)) for field in msgspec.structs.fields(record))


def nested_record(value: object, /) -> TypeGuard[msgspec.Struct]:
    """Whether a record field's value is a record whose fields a nested panel holds, excluding node content."""
    return isinstance(value, msgspec.Struct) and not isinstance(value, Content)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["decoded", "item_key"]
