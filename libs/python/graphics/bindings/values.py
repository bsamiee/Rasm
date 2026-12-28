"""Native records from plain values and back, on any machine that has the listing of a library."""

from collections.abc import Callable, Iterator, Mapping
import ctypes
from functools import cache, cached_property, reduce
from itertools import chain, groupby, starmap
import re
from types import MappingProxyType
from typing import Final, Protocol, runtime_checkable

from expression import Error, Ok
import msgspec
import numpy

from rasm.bindings.listing import Control, Description, Field, Function, Listing, named, NativeType, Preset, Record
from rasm.records.faults import accumulated, Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

_STEP: Final = re.compile(r"\w+")

# --- [TYPES] ----------------------------------------------------------------------------


@runtime_checkable
class Native(Protocol):
    """Value a record takes in its native form, as a texture gives its address and a solver its handle."""

    @property
    def native(self) -> object:
        """Address, handle or record that fills the member, valid while this value lives."""


class _Types(msgspec.Struct, frozen=True, eq=False):
    """C types of one set of declarations, `structure` by record and `native` by type and pointer depth."""

    structure: Callable[[str], type[ctypes.Structure]]
    native: Callable[[NativeType], "type[ctypes._CDataType]"]


class Records(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Builds the records of a library from its listing, with the library itself neither loaded nor needed.

    `resolved` reads text for the types whose names the declarations leave out, by type.
    """

    listing: Listing
    resolved: Mapping[str, Callable[[str], Outcome[object]]] = MappingProxyType({})

    @cached_property
    def types(self) -> _Types:
        """C types of the declarations, shared by every reader of the same listing."""
        interface = self.listing.interface
        return _types(frozenset(interface.records.items()), frozenset(interface.scalars.items()))

    def record(self, kind: str, values: Mapping[str, object], place: str = "", /) -> Outcome[ctypes.Structure]:
        """Builds a record from values by member, which keeps the records its pointers reach.

        A value is a number, a sequence of lanes, the name of a case, a mapping for a record, a sequence
        of mappings for a list, or a `Native`. A list sets the count its record holds beside it. Text at
        `base` names the preset the rest starts from, the first of the record where none is named.

        Args:
            kind: Record by its native name.
            values: Values by member name.
            place: Where the record stands in what the caller wrote, which each fault names.

        Returns:
            Record, or a fault for each name the record does not hold, each value a member does not take and each number outside its limits.
        """
        match values:
            case {"base": str(base), **stated}:
                started = self._started(kind, base, place or kind)
            case stated:
                started = self._started(kind, None, place or kind)
        return started.bind(lambda record: self._filled(kind, record, stated, place))

    def _started(self, kind: str, base: str | None, place: str, /) -> Outcome[ctypes.Structure]:
        """Returns a record at a preset, or at 0 moved to the nearest number each control accepts."""
        description = self.listing.descriptions.get(kind, Description(name=kind))

        def seeded(preset: Preset, /) -> ctypes.Structure:
            record = self.types.structure(kind)()
            _place(record, preset.values)
            return record

        def cleared() -> Outcome[ctypes.Structure]:
            record = self.types.structure(kind)()
            nearest = {control: control.least if control.least is not None and control.least > 0 else control.most for control in description.parameters if control.outside(0)}
            _place(record, {control.path: (limit,) * control.lanes for control, limit in nearest.items() if limit is not None})

            def held(control: Control, part: str, /) -> Outcome[None]:
                return self._started(part, None, place).map(lambda value: setattr(record, control.path, value))

            return accumulated(held(control, control.part) for control in description.parameters if control.kind == "part" and control.part is not None and control.count is None).map(lambda _: record)

        match base, description.settings:
            case str(), _:
                return named(description.presets, base, place).map(seeded)
            case None, (first, *_):
                return Ok(seeded(first))
            case _:
                return cleared()

    def _filled(self, kind: str, record: ctypes.Structure, values: Mapping[str, object], place: str, /) -> Outcome[ctypes.Structure]:
        members = self.listing.interface.records[kind].members
        description = self.listing.descriptions.get(kind)
        controls: Mapping[str, Control] = {} if description is None else description.controls

        def filled(name: str, value: object, /) -> Outcome[None]:
            at = f"{place}.{name}" if place else name

            def assigned(member: Field, held: object, /) -> Outcome[None]:
                try:
                    setattr(record, name, held)
                except (TypeError, ValueError, RuntimeError, OverflowError):
                    return Error(Fault.of(Reason.OUTSIDE, at, value, member=member.type))
                if isinstance(value, list | tuple) and (counter := _counter(members, member, self.listing.interface.records)) is not None and counter not in values:
                    setattr(record, counter, len(value))
                return Ok(None)

            def stored(member: Field, /) -> Outcome[None]:
                held = self._stored(member, getattr(record, name), value, at)
                return held.bind(lambda held: _within(controls.get(name), held, at)).bind(lambda held: assigned(member, held))

            return named(members, name, place or kind).bind(stored)

        return accumulated(starmap(filled, values.items())).map(lambda _: record)

    def _stored(self, member: Field, present: object, value: object, place: str, /) -> Outcome[object]:
        """Turns a value into what the member's C type takes, a record over what already stands there."""
        interface = self.listing.interface
        layout = interface.records.get(member.type)
        match value:
            case Native(native=ctypes.Structure() as held) if layout is not None:
                copied = self.types.structure(member.type).from_buffer_copy(held)
                return Ok(ctypes.pointer(copied) if member.pointer else copied)
            case Native(native=native):
                return Ok((native,) if isinstance(native, int) and layout is not None and not member.pointer else native)
            case str() if member.type in self.resolved:
                return self.resolved[member.type](value)
            case str() if member.type in interface.cases:
                return named(interface.cases[member.type], value, place)
            case str() if member.type == "char" and member.pointer:
                return Ok(value.encode())
            case Mapping() if layout is not None and member.count <= 1:
                stated = {str(name): held for name, held in value.items()}
                if member.pointer:
                    return self.record(member.type, stated, place).map(_pointed)
                if isinstance(stated.get("base"), str) or not isinstance(present, ctypes.Structure):
                    return self.record(member.type, stated, place)
                return self._filled(member.type, type(present).from_buffer_copy(present), stated, place)
            case list() | tuple() if member.type in interface.cases and not member.pointer:
                single = msgspec.structs.replace(member, count=1)
                held = accumulated(self._stored(single, None, name, f"{place}[{index}]") for index, name in enumerate(value))
                return held if member.count > 1 else held.map(lambda bits: sum({bit for bit in bits if isinstance(bit, int)}))
            case list() | tuple() if layout is not None and not member.pointer and member.count <= 1 and _lists(layout):
                return self.record(member.type, {_lists(layout)[0]: value}, place)
            case list() | tuple() if layout is not None and (member.pointer or member.count > 1) and any(isinstance(row, Mapping | Native) for row in value):
                return self._rows(member, value, place)
            case list() | tuple() if member.pointer:
                return Ok((self.types.native(NativeType(type=member.type, pointer=member.pointer - 1)) * len(value))(*_lanes(value)))
            case list() | tuple():
                return Ok(_lanes(value))
            case _:
                return Ok(value)

    def _rows(self, member: Field, rows: "list[object] | tuple[object, ...]", place: str, /) -> Outcome[object]:
        """Builds the entries of a list as one array."""
        if not member.pointer and len(rows) > member.count:
            return Error(Fault.of(Reason.OUTSIDE, place, len(rows), member=f"{member.count} entries"))

        def entry(index: int, row: object, /) -> Outcome[object]:
            at = f"{place}[{index}]"
            match row:
                case Native():
                    return self._stored(msgspec.structs.replace(member, pointer=max(member.pointer - 1, 0), count=1), None, row, at)
                case Mapping():
                    return self.record(member.type, {str(name): held for name, held in row.items()}, at)
                case _:
                    return Error(Fault.of(Reason.OUTSIDE, at, row, member=member.type))

        def joined(entries: tuple[object, ...], /) -> object:
            count, depth = (len(entries), member.pointer - 1) if member.pointer else (member.count, 0)
            return (self.types.native(NativeType(type=member.type, pointer=depth)) * count)(*entries)

        return accumulated(starmap(entry, enumerate(rows))).map(joined)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [VALUES]


def to_builtins(value: object, /) -> object:
    """Converts a native value to plain Python, a record to a mapping by member and a vector to its lanes."""
    match value:
        case ctypes.Structure():
            names = tuple(name for name, *_ in value._fields_)
            held = tuple(to_builtins(getattr(value, name)) for name in names)
            return held if names == tuple("xyzw")[: len(names)] else MappingProxyType(dict(zip(names, held, strict=True)))
        case ctypes.Array():
            return tuple(map(to_builtins, value))
        case _:
            return value


def _lanes(value: "list[object] | tuple[object, ...]", /) -> tuple[object, ...]:
    """Freezes nested sequences, as a C vector or matrix takes tuples alone."""
    return tuple(_lanes(lane) if isinstance(lane, list | tuple) else lane for lane in value)


def _numbers(value: object, /) -> Iterator[float]:
    match value:
        case bool():
            return iter(())
        case int() | float():
            return iter((float(value),))
        case tuple():
            return chain.from_iterable(map(_numbers, value))
        case _:
            return iter(())


def _within(control: Control | None, value: object, place: str, /) -> Outcome[object]:
    """Keeps a value whose numbers lie within the limits of its control."""
    broken = None if control is None else next(filter(control.outside, _numbers(value)), None)
    if control is None or broken is None:
        return Ok(value)
    limits = " to ".join("any" if limit is None else f"{limit:g}" for limit in (control.least, control.most))
    return Error(Fault.of(Reason.OUTSIDE, place, broken, member=f"{limits} {control.code}" if control.code != "1" else limits))


def _place(record: ctypes.Structure, values: Mapping[str, tuple[float, ...]], /) -> None:
    """Writes lanes at paths inside a record, a number in brackets counting the entries of an array."""

    def step(held: object, name: str, /) -> object:
        return held[int(name)] if isinstance(held, ctypes.Array) else getattr(held, name)

    for path, lanes in values.items():
        *steps, last = _STEP.findall(path)
        owner = reduce(step, steps, record)
        held = lanes if isinstance(step(owner, last), ctypes.Structure | ctypes.Array) else lanes[0]
        if isinstance(owner, ctypes.Array):
            owner[int(last)] = held
        else:
            setattr(owner, last, held)


def _pointed(record: ctypes.Structure, /) -> object:
    return ctypes.pointer(record)


# --- [LISTS]


def _lists(layout: Record, /) -> tuple[str, ...]:
    """Names the one pointer of a record that is a list by itself, a first entry with their count."""
    pointers = tuple(name for name, member in layout.members.items() if member.pointer)
    return pointers if len(pointers) == 1 and "count" in layout.members else ()


def _counter(members: Mapping[str, Field], member: Field, records: Mapping[str, Record], /) -> str | None:
    """Finds the member that counts a list, as `volume_count` stands for `volumes` and a lone `count` for the one list of records beside it."""
    own = next((counter for counter in members if counter.endswith("_count") and member.name.startswith(counter.removesuffix("_count")[:-1])), None)
    listed = member.type in records and (member.pointer > 0 or member.count > 1)
    return "count" if own is None and listed and "count" in members else own


# --- [TYPES]


@cache
def _types(declarations: frozenset[tuple[str, Record]], representations: frozenset[tuple[str, str]], /) -> _Types:
    """Builds ctypes pointer and record types once for the same declarations, as two types of one name never fit each other."""
    records, scalars = dict(declarations), dict(representations)

    def native(value: NativeType, /) -> "type[ctypes._CDataType]":
        depth = value.pointer
        match value.type:
            case "void":
                kind, depth = ctypes.c_void_p, depth - 1
            case "char" if depth:
                kind, depth = ctypes.c_char_p, depth - 1
            case "char":
                kind = ctypes.c_char
            case "size_t":
                kind = ctypes.c_size_t
            case "bool":
                kind = ctypes.c_bool
            case name:
                kind = structure(name) if name in records else numpy.ctypeslib.as_ctypes_type(scalars[name])
        return reduce(lambda element, _: ctypes.POINTER(element), range(depth), kind)

    def member(field: Field | Function, /) -> "type[ctypes._CDataType]":
        if isinstance(field, Function):
            result = None if field.result.type == "void" and not field.result.pointer else native(field.result)
            return ctypes.CFUNCTYPE(result, *map(native, field.parameters))
        kind = native(field)
        return kind * field.count if field.count > 1 else kind

    @cache
    def structure(name: str, /) -> type[ctypes.Structure]:
        record = records[name]
        members = [[(field.name, member(field)) for field in fields] for _, fields in groupby(record.fields, key=lambda field: field.offset)]
        unions = {f"at_{index}": type(f"{name}_{index}", (ctypes.Union,), {"_fields_": fields}) for index, fields in enumerate(members) if len(fields) > 1}
        fields = [(f"at_{index}", unions[f"at_{index}"]) if len(fields) > 1 else fields[0] for index, fields in enumerate(members)]
        return type(name, (ctypes.Structure,), {} if record.size is None else {"_align_": record.alignment, "_anonymous_": tuple(unions), "_fields_": fields})

    return _Types(structure=structure, native=native)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Native", "Records", "to_builtins"]
