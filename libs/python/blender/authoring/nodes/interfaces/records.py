"""Controls of records and of tuples of records, read as sockets and set from values or expressions."""

from collections import Counter
from collections.abc import Iterator, Mapping
from enum import EnumType
from functools import partial
from itertools import starmap
from types import MemberDescriptorType
from typing import get_args, get_origin, NamedTuple, Protocol, runtime_checkable

from expression import NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec.structs

from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.values import Value
from rasm.nodes.graphs.content import Content
from rasm.nodes.interfaces.menus import MenuItem
from rasm.nodes.interfaces.ports import Socket, union_members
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


class Part(NamedTuple):
    """Named part of a record or tuple: a control with its socket, or a value holding parts of its own."""

    name: str
    value: object
    annotation: object
    socket: Option[Socket]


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


def parts(held: object, annotation: object = None, /) -> tuple[Part, ...]:
    """Fields of a record in order, or members of a tuple, none for any other value.

    A tuple of declared length (`tuple[Wave, Wave]`) names its members by position. In a
    tuple of any length a record goes by its class, numbered from its second occurrence, so
    a new stage renames no other.
    """
    match held:
        case Content():
            return ()
        case Socketed(sockets=sockets):
            declared = {socket.key: socket for socket in sockets}
            return tuple(Part(name, value, None, option.of_optional(declared.get(name))) for name, value in msgspec.structs.asdict(held).items()) if isinstance(held, msgspec.Struct) else ()
        case msgspec.Struct():
            fields = ((field.name, getattr(held, field.name), field.type) for field in msgspec.structs.fields(held))
            return tuple(Part(name, value, kind, Socket.of(name, kind, value)) for name, value, kind in fields)
        case tuple():
            lanes = next((get_args(kind) for kind, _ in union_members(annotation) if get_origin(kind) is tuple), ())
            if len(lanes) == len(held) and Ellipsis not in lanes:
                return tuple(Part(str(index), value, lane, Socket.of(str(index), lane, value)) for index, (value, lane) in enumerate(zip(held, lanes, strict=True), 1))
            names = tuple(item_key(type(value)) for value in held)
            earlier = (Counter(names[:index])[name] for index, name in enumerate(names))
            return tuple(Part(f"{name}_{count + 1}" if count else name, value, None, NOTHING) for name, value, count in zip(names, held, earlier, strict=True) if isinstance(value, msgspec.Struct))
        case _:
            return ()


def controls(held: object, /, *path: object, annotation: object = None) -> Iterator[tuple[Key, Part]]:
    """Every control at any depth with its item key under a path."""
    for part in parts(held, annotation):
        if part.socket.is_some():
            yield item_key(*path, part.name), part
        else:
            yield from controls(part.value, *path, part.name, annotation=part.annotation)


def bound[T](held: T, values: Mapping[Key, object], /, *path: object, annotation: object = None) -> T:
    """Returns the same record or tuple with each control `values` holds set to it, whether a value or the expression that reads its socket."""
    changes = {
        part.name: value
        for part in parts(held, annotation)
        for value in (values.get(item_key(*path, part.name), part.value) if part.socket.is_some() else bound(part.value, values, *path, part.name, annotation=part.annotation),)
        if value is not part.value
    }
    match held:
        case _ if not changes:
            return held
        case msgspec.Struct():
            return msgspec.structs.replace(held, **changes)
        case tuple():
            named = {id(part.value): changes.get(part.name, part.value) for part in parts(held, annotation)}
            return type(held)(named.get(id(value), value) for value in held)
        case _:
            return held


def decoded[T: msgspec.Struct](record: T, values: Mapping[Key, Value], /, *path: object) -> Outcome[T]:
    """Decodes a record from socket values by item key, every control without a value keeping the record's."""

    def read(key: Key, part: Part) -> Outcome[tuple[Key, object]]:
        choices = next((kind for kind, _ in union_members(part.annotation) if isinstance(kind, EnumType)), ())
        value = MenuItem.member(choices, str(values[key])).map(lambda member: member.value).default_value(values[key])
        return catch(msgspec.convert, exception=msgspec.ValidationError)(value, part.annotation).map_error(partial(Fault.of, Reason.INVALID, type(record), member=key)).map(lambda held: (key, held))

    def rebuilt(rows: tuple[tuple[Key, object], ...]) -> Outcome[T]:
        return catch(catch(lambda: bound(record, dict(rows), *path), exception=TypeError), exception=ValueError)().map_error(partial(Fault.of, Reason.INVALID, type(record)))

    return accumulated(starmap(read, ((key, part) for key, part in controls(record, *path) if key in values))).bind(rebuilt) if values else Ok(record)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["bound", "decoded", "item_key"]
