"""Fields of a record as the controls of a group: the sockets they take, and the record with values or expressions in their place."""

from collections.abc import Iterator, Mapping
from enum import Enum
from functools import partial
from math import isclose
from operator import getitem
from types import GenericAlias, MemberDescriptorType
from typing import Annotated, get_args, get_origin, Protocol, runtime_checkable, Self, TypeAliasType, Union

from expression import Error, Ok
from expression.extra.result import catch
import msgspec.structs
import numpy

from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.values import Value
from rasm.nodes.interfaces.items import MenuItem
from rasm.nodes.interfaces.sockets import Fixed, Socket, Toggle, value_types
from rasm.nodes.settings.contents import NodeContent
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.names import words

# --- [TYPES] ----------------------------------------------------------------------------


@runtime_checkable
class Socketed(Protocol):
    """Record stating the group sockets its fields take (the inputs of a node) in place of the sockets its field types give."""

    @property
    def sockets(self) -> tuple[Socket, ...]:
        """Group sockets keyed by field name."""
        ...


class Part(msgspec.Struct, frozen=True):
    """Named value of a record, tuple or signature: a control with its socket, or a value holding parts of its own."""

    name: str
    value: object
    annotation: object
    socket: Socket | None

    @classmethod
    def of(cls, name: str, value: object, annotation: object, /) -> Self:
        """Builds the part with the socket its type gives."""
        return cls(name, value, annotation, Socket.of(name, annotation, value).to_optional())

    @property
    def toggle(self) -> bool:
        """Whether the part is the checkbox of the panel its record makes."""
        return any(entry is Toggle for _, metadata in value_types(self.annotation) for entry in metadata)

    def key(self, *path: object) -> Identifier:
        """Item key of the control under a path, a panel's checkbox going by the panel itself."""
        return item_key(*path) if path and self.toggle else item_key(*path, self.name)

    def controls(self, *path: object) -> Iterator[tuple[Identifier, "Part"]]:
        """The part itself or every control within it, with its item key under a path."""
        return iter(((self.key(*path), self),)) if self.socket is not None else controls(self.value, *path, self.name, annotation=self.annotation)

    def replaced(self, values: Mapping[Identifier, object], *path: object) -> object:
        """Returns the value with every control `values` holds set to it."""
        return values.get(self.key(*path), self.value) if self.socket is not None else replace_controls(self.value, values, *path, self.name, annotation=self.annotation)


# --- [OPERATIONS] -----------------------------------------------------------------------


def item_key(*parts: object) -> Identifier:
    """Joins key path into item key: field descriptors by name, case classes and type aliases in snake case, other parts as text."""

    def part(value: object) -> str:
        match value:
            case MemberDescriptorType():
                return value.__name__
            case type() | TypeAliasType():
                return "_".join(word.lower() for word in words(value.__name__))
            case _:
                return str(value)

    return "_".join(map(part, parts))


def parts(held: object, annotation: object = None, /) -> tuple[Part, ...]:
    """Fields of a record in order, or members of a tuple, none for any other value.

    Returns:
        Fields by name, and members by position. A record in a tuple of any length goes by the
        text in its `key` field, so an edit of the tuple renames none, else by its class. A name
        that occurs again is numbered from the second.
    """

    def named(value: object) -> Identifier:
        match value:
            case msgspec.Struct(key=str(key)) if key:
                return key
            case _:
                return item_key(type(value))

    types = value_types(annotation)
    fixed = tuple(entry for _, metadata in types for entry in metadata if entry is Fixed)
    match held:
        case NodeContent() | IdName():
            return ()
        case msgspec.Struct() if isinstance(held, Socketed) and not fixed:
            sockets = {socket.key: socket for socket in held.sockets}
            return tuple(Part(field.name, getattr(held, field.name), field.type, sockets.get(field.name)) for field in msgspec.structs.fields(held))
        case msgspec.Struct():
            return tuple(Part.of(field.name, getattr(held, field.name), annotated(field.type, fixed)) for field in msgspec.structs.fields(held))
        case tuple():
            kind, metadata = next(((kind, metadata) for kind, metadata in types if get_origin(kind) is tuple), (tuple[object, ...], ()))
            lanes, names = get_args(kind), tuple(map(named, held))
            listed = Ellipsis in lanes
            shared = tuple(msgspec.Meta(description=entry.description, extra=entry.extra) if isinstance(entry, msgspec.Meta) else entry for entry in metadata)
            members = tuple(Part.of(str(index), value, annotated(lane, shared)) for index, (value, lane) in enumerate(zip(held, lanes[:1] * len(held) if listed else lanes, strict=True), 1))
            numbered = (name if (count := names[:index].count(name)) == 1 else f"{name}_{count}" for index, name in enumerate(names, 1))
            return tuple(msgspec.structs.replace(part, name=name) if listed and part.socket is None else part for part, name in zip(members, numbered, strict=True))
        case _:
            return ()


def controls(held: object, /, *path: object, annotation: object = None) -> Iterator[tuple[Identifier, Part]]:
    """Every control at any depth with its item key under a path."""
    return (row for part in parts(held, annotation) for row in part.controls(*path))


def replace_controls[T](held: T, values: Mapping[Identifier, object], /, *path: object, annotation: object = None) -> T:
    """Returns the same record or tuple with each control `values` holds set to it, whether a value or the expression that reads its socket."""
    held_parts = parts(held, annotation)
    changes = {part.name: value for part in held_parts if (value := part.replaced(values, *path)) is not part.value}
    match held:
        case msgspec.Struct() if changes:
            return msgspec.structs.replace(held, **changes)
        case tuple() if changes:
            return type(held)(changes.get(part.name, part.value) for part in held_parts)
        case _:
            return held


def decode_controls[T: msgspec.Struct](record: T, values: Mapping[Identifier, Value], /, *path: object) -> Outcome[T]:
    """Decodes a record from socket values by item key, every control without a value keeping the record's."""

    def read(key: Identifier, part: Part, socket: Socket) -> Outcome[tuple[Identifier, object]]:
        held = values[key]
        choices = (choice for kind, _ in value_types(part.annotation) if isinstance(kind, type) and issubclass(kind, Enum) for choice in kind)

        def exact[V](lane: V) -> V | float:
            """Gives back the limit a socket rounded to single precision."""
            limits = (limit for limit in (socket.min_value, socket.max_value) if limit is not None)
            return next((limit for limit in limits if isclose(limit, lane, rel_tol=float(numpy.finfo(numpy.float32).eps))), lane) if isinstance(lane, float) else lane

        def converted() -> Outcome[object]:
            lanes = len(part.value) if isinstance(part.value, tuple) else None
            value = tuple(map(exact, held[:lanes])) if isinstance(held, tuple) else exact(held)
            return catch(msgspec.convert, exception=msgspec.ValidationError)(value, value_form(part.annotation)).map_error(partial(Fault.of, Reason.INVALID, type(record), member=key))

        return MenuItem.member(choices, str(held)).map(Ok[object]).default_with(converted).map(lambda value: (key, value))

    def rebuilt(rows: tuple[tuple[Identifier, object], ...]) -> Outcome[T]:
        try:
            return Ok(replace_controls(record, dict(rows), *path))
        except (TypeError, ValueError) as error:
            return Error(Fault.of(Reason.INVALID, type(record), error))

    return accumulated(read(key, part, part.socket) for key, part in controls(record, *path) if key in values and part.socket is not None).bind(rebuilt) if values else Ok(record)


def value_form(annotation: object, /) -> object:
    """Type of the values a control takes, without the types that only connect to it."""
    forms = tuple(
        annotated(GenericAlias(tuple, tuple(lane if lane is Ellipsis else value_form(lane) for lane in get_args(kind))) if get_origin(kind) is tuple else kind, metadata)
        for kind, metadata in value_types(annotation)
        if kind is IdName or not (isinstance(kind, type) and issubclass(kind, msgspec.Struct))
    )
    return getitem(Union, forms) if forms else object


def annotated(kind: object, metadata: tuple[object, ...], /) -> object:
    """Type under metadata, innermost first."""
    return getitem(Annotated, (kind, *metadata)) if metadata else kind


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Part", "controls", "decode_controls", "item_key", "parts", "replace_controls"]
