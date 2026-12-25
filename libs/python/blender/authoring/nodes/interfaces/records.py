"""Controls of records and of tuples of records, read as sockets and set from values or expressions."""

from collections.abc import Iterator, Mapping
from enum import EnumType
from functools import partial
from itertools import starmap
from types import MemberDescriptorType
from typing import get_args, get_origin, NamedTuple, Protocol, runtime_checkable

from expression import Error, NOTHING, Ok, Option, option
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
        case msgspec.Struct():
            declared = {socket.key: socket for socket in held.sockets} if isinstance(held, Socketed) else None
            return tuple(
                Part(field.name, value, field.type, Socket.of(field.name, field.type, value) if declared is None else option.of_optional(declared.get(field.name)))
                for field in msgspec.structs.fields(held)
                for value in (getattr(held, field.name),)
            )
        case tuple():
            lanes = next((get_args(kind) for kind, _ in union_members(annotation) if get_origin(kind) is tuple), ())
            if len(lanes) == len(held) and Ellipsis not in lanes:
                return tuple(Part(str(index), value, lane, Socket.of(str(index), lane, value)) for index, (value, lane) in enumerate(zip(held, lanes, strict=True), 1))
            names = tuple(item_key(type(value)) for value in held)
            return tuple(Part(f"{name}_{count}" if (count := names[:index].count(name)) > 1 else name, value, None, NOTHING) for index, (name, value) in enumerate(zip(names, held, strict=True), 1))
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
    rows = tuple(
        (part, values.get(item_key(*path, part.name), part.value) if part.socket.is_some() else bound(part.value, values, *path, part.name, annotation=part.annotation)) for part in parts(held, annotation)
    )
    changes = {part.name: value for part, value in rows if value is not part.value}
    match held:
        case msgspec.Struct() if changes:
            return msgspec.structs.replace(held, **changes)
        case tuple() if changes:
            return type(held)(value for _, value in rows)
        case _:
            return held


def decoded[T: msgspec.Struct](record: T, values: Mapping[Key, Value], /, *path: object) -> Outcome[T]:
    """Decodes a record from socket values by item key, every control without a value keeping the record's."""

    def read(key: Key, part: Part) -> Outcome[tuple[Key, object]]:
        choices = next((kind for kind, _ in union_members(part.annotation) if isinstance(kind, EnumType)), ())
        value = MenuItem.member(choices, str(values[key])).map(lambda member: member.value).default_value(values[key])
        return catch(msgspec.convert, exception=msgspec.ValidationError)(value, part.annotation).map_error(partial(Fault.of, Reason.INVALID, type(record), member=key)).map(lambda held: (key, held))

    def rebuilt(rows: tuple[tuple[Key, object], ...]) -> Outcome[T]:
        try:
            return Ok(bound(record, dict(rows), *path))
        except (TypeError, ValueError) as error:
            return Error(Fault.of(Reason.INVALID, type(record), error))

    return accumulated(starmap(read, ((key, part) for key, part in controls(record, *path) if key in values))).bind(rebuilt) if values else Ok(record)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["bound", "decoded", "item_key"]
