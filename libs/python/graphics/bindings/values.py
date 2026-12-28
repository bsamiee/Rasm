"""Native records from plain values and back, on any machine that has the listing of a library."""

from collections.abc import Callable, Iterator, Mapping
import ctypes
from functools import cache, cached_property, partial, reduce
from itertools import chain, groupby, starmap
import re
from types import MappingProxyType
from typing import Final, Protocol, runtime_checkable

from expression import Error, Ok
import msgspec
import numpy

from rasm.bindings.listing import Control, Description, Field, Function, Listing, named, NativeType, Preset, Record
from rasm.records.faults import accumulated, combined, converted_value, Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

_STEP: Final = re.compile(r"\w+")

# --- [TYPES] ----------------------------------------------------------------------------


@runtime_checkable
class Native(Protocol):
    """Value a record takes in its native form, as a texture gives its address and a solver its handle."""

    @property
    def native(self) -> object:
        """Address, handle or record that fills the member, valid while this value lives."""


class _Follows(msgspec.Struct, frozen=True, kw_only=True, forbid_unknown_fields=True):
    """What a number follows: a field, a lane of it and the value the number has at each knot, none passing the field through."""

    field: object
    lane: str = "x"
    knots: tuple[tuple[float, float | tuple[float, ...]], ...] = ()
    blend: str = "smooth"
    measure: str = "value"
    reach: str = "texel"
    value: object = None


class _Answer(msgspec.Struct, frozen=True, kw_only=True):
    """A number a field answers: its bytes from the start of its row, and the list and entry that row is, 0 for the record itself."""

    offset: int
    lanes: int
    scalar: str
    rows: int
    row: int
    follows: Mapping[str, object]
    place: str

    @property
    def field(self) -> object:
        """The field it follows, as text where the scene states that one by name."""
        return self.follows["field"]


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

        A value is a number, a sequence of lanes, the name of a case, a mapping for a record or the name of
        its preset, a sequence of those for a list, or a `Native`. A list sets the count its record holds
        beside it. Text at `base` names the preset the rest starts from, the first of the record where none
        is named, and `None` there starts from none.

        In a scene that takes fields, `{"field": ..., "lane": "x", "knots": [[at, value], ...]}` stands for a number
        that follows one from place to place and in time, `value` what it is without. The field is a mapping with its
        `stage`, a `Volume`, or the name of one the scene states under `fields`.

        Args:
            kind: Record by its native name.
            values: Values by member name.
            place: Where the record stands in what the caller wrote, which each fault names.

        Returns:
            Record, or a fault for each name the record does not hold, each value a member does not take and each number outside its limits.
        """
        records = self.listing.interface.records
        graph = next((name for name, member in records[kind].members.items() if member.type in records and {"fields", "controls"} <= records[member.type].members.keys()), None)
        return self._built(kind, values, place) if graph is None else self._followed(kind, graph, values, place)

    def _built(self, kind: str, values: Mapping[str, object], place: str, /) -> Outcome[ctypes.Structure]:
        match values:
            case {"base": str(base), **stated}:
                description = self.listing.descriptions.get(kind, Description(name=kind))
                started = named(description.presets, base, place or kind).map(partial(self._seeded, kind))
            case {"base": None, **stated}:
                started = self._cleared(kind, place or kind)
            case stated:
                started = self._started(kind, place or kind)
        return started.bind(lambda record: self._filled(kind, record, stated, place))

    def _started(self, kind: str, place: str, /) -> Outcome[ctypes.Structure]:
        """Returns a record at its first preset, or cleared where it has none."""
        first = next(iter(self.listing.descriptions.get(kind, Description(name=kind)).settings), None)
        return self._cleared(kind, place) if first is None else Ok(self._seeded(kind, first))

    def _cleared(self, kind: str, place: str, /) -> Outcome[ctypes.Structure]:
        """Returns a record at 0, moved to the nearest number each control accepts, its parts as they start."""
        record, description = self.types.structure(kind)(), self.listing.descriptions.get(kind, Description(name=kind))
        nearest = {control: control.least if control.least is not None and control.least > 0 else control.most for control in description.parameters if control.outside(0)}
        _place(record, {control.path: (limit,) * control.lanes for control, limit in nearest.items() if limit is not None})
        parts = {control: control.part for control in description.parameters if control.kind == "part" and control.part is not None and control.count is None}
        return accumulated(self._started(part, place).map(partial(setattr, record, control.path)) for control, part in parts.items()).map(lambda _: record)

    def _seeded(self, kind: str, preset: Preset, /) -> ctypes.Structure:
        record = self.types.structure(kind)()
        _place(record, preset.values)
        return record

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
            case Native(native=ctypes.Structure() as held) | (ctypes.Structure() as held) if layout is not None:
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
            case str() if layout is not None and member.count <= 1 and self.listing.descriptions.get(member.type, Description(name=member.type)).settings:
                return self._stored(member, None, {"base": value}, place)
            case float() if abs(value - round(value)) < 1e-6 and numpy.dtype(interface.scalars.get(member.type, "float32")).kind in "iu":
                return Ok(round(value))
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
            case list() | tuple() if layout is not None and (member.pointer or member.count > 1) and any(isinstance(row, Mapping | Native | ctypes.Structure | str) for row in value):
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
                case Native() | ctypes.Structure():
                    return self._stored(msgspec.structs.replace(member, pointer=max(member.pointer - 1, 0), count=1), None, row, at)
                case Mapping():
                    return self.record(member.type, {str(name): held for name, held in row.items()}, at)
                case str():
                    return self.record(member.type, {"base": row}, at)
                case _:
                    return Error(Fault.of(Reason.OUTSIDE, at, row, member=member.type))

        def joined(entries: tuple[object, ...], /) -> object:
            count, depth = (len(entries), member.pointer - 1) if member.pointer else (member.count, 0)
            return (self.types.native(NativeType(type=member.type, pointer=depth)) * count)(*entries)

        return accumulated(starmap(entry, enumerate(rows))).map(joined)

    # --- [FIELDS]

    def _followed(self, kind: str, graph: str, values: Mapping[str, object], place: str, /) -> Outcome[ctypes.Structure]:
        """Builds a scene with the fields its numbers follow, those it states by name first."""
        stated = values.get("fields")
        shared = {str(name): field for name, field in stated.items()} if isinstance(stated, Mapping) else {}
        names = {name: number for number, name in enumerate(shared, 1)}
        plain, answers = self._parted(kind, {name: value for name, value in values.items() if name != "fields"}, names, place)
        own = tuple(answer for answer in answers if not isinstance(answer.field, str))
        fields = (*((f"{place or kind}.fields.{name}", field) for name, field in shared.items()), *((answer.place, answer.field) for answer in own))

        def numbered(answer: _Answer, /) -> Outcome[ctypes.Structure]:
            number = named(names, answer.field, answer.place) if isinstance(answer.field, str) else Ok(len(names) + 1 + own.index(answer))
            return number.bind(partial(self._control, answer))

        def joined(nodes: tuple[ctypes.Structure, ...], controls: tuple[ctypes.Structure, ...], /) -> Outcome[ctypes.Structure]:
            rows = {name: held for name, held in (("fields", nodes), ("controls", controls)) if held}
            return self._built(kind, {**plain, graph: rows} if rows else plain, place).map(lambda record: _keeping(record, nodes, controls))

        return combined(accumulated(self._node(field, names, at) for at, field in fields), accumulated(map(numbered, answers))).bind(joined)

    def _parted(
        self, kind: str, values: Mapping[str, object], names: Mapping[str, int], place: str, /, *, first: int = 0, rows: int = 0, row: int = 0
    ) -> tuple[dict[str, object], tuple[_Answer, ...]]:
        """Takes the numbers that follow a field out of values, those of a preset included, and writes the number of a named field in the place of its name."""
        interface = self.listing.interface
        records, members = interface.records, interface.records[kind].members

        def answer(member: Field, lane: int | None, follows: Mapping[str, object], at: str, /) -> _Answer:
            layout = records.get(member.type)
            kinds = tuple(field.type for field in layout.fields if isinstance(field, Field)) if layout is not None else (member.type,) * member.count
            scalar = interface.scalars[kinds[0]]
            offset = first + member.offset + (lane or 0) * numpy.dtype(scalar).itemsize
            return _Answer(offset=offset, lanes=len(kinds) if lane is None else 1, scalar=scalar, rows=rows, row=row, follows=follows, place=at)

        def part(name: str, value: object, /) -> tuple[object, tuple[_Answer, ...]]:
            member, at = members.get(name), f"{place}.{name}" if place else name
            if member is None:
                return value, ()
            layout, offset = records.get(member.type), first + member.offset
            match value:
                case str() if value in names and layout is None and member.type not in interface.cases:
                    return names[value], ()
                case {"field": _} if layout is None or "field" not in layout.members:
                    return value.get("value"), (answer(member, None, value, at),)
                case str() | Mapping() if layout is not None and not member.pointer and member.count <= 1:
                    return self._parted(member.type, {"base": value} if isinstance(value, str) else value, names, at, first=offset, rows=rows, row=row)
                case list() | tuple() if layout is not None and (member.pointer or member.count > 1 or _lists(layout)):
                    entry = layout.members[_lists(layout)[0]].type if not member.pointer and _lists(layout) else member.type
                    size = 0 if member.pointer or _lists(layout) else layout.size or 0
                    where = [{"first": offset + index * size, "rows": rows, "row": row} if size else {"rows": offset + 1, "row": index} for index in range(len(value))]
                    held = [
                        self._parted(entry, {"base": item} if isinstance(item, str) else item, names, f"{at}[{index}]", **where[index]) if isinstance(item, str | Mapping) else (item, ())
                        for index, item in enumerate(value)
                    ]
                    return [item for item, _ in held], tuple(chain.from_iterable(answers for _, answers in held))
                case list() | tuple():
                    followed = tuple(answer(member, lane, item, f"{at}[{lane}]") for lane, item in enumerate(value) if isinstance(item, Mapping))
                    return ([item.get("value", 0.0) if isinstance(item, Mapping) else item for item in value] if followed else value), followed
                case _:
                    return value, ()

        parts = {name: part(name, value) for name, value in values.items()}
        description = self.listing.descriptions.get(kind)
        preset = None if description is None else description.presets.get(str(values.get("base")))
        kept = {} if preset is None else {path: follows for path, follows in preset.follows.items() if _STEP.findall(path)[0] not in values}
        looks = tuple(answer(members[name], int(lane[0]) if lane else None, follows, f"{place}.{path}") for path, follows in kept.items() for name, *lane in (_STEP.findall(path),))
        return {name: value for name, (value, _) in parts.items() if value is not None}, (*looks, *chain.from_iterable(answers for _, answers in parts.values()))

    def _node(self, field: object, names: Mapping[str, int], place: str, /) -> Outcome[ctypes.Structure]:
        """Builds a field of a scene, whose own numbers can follow those stated by name before it."""

        def built(stage: str, record: Outcome[ctypes.Structure], answers: tuple[_Answer, ...], /) -> Outcome[ctypes.Structure]:
            kind = named(self.listing.interface.cases["field_kind"], stage.removeprefix("field_"), place)
            controls = accumulated(named(names, str(answer.field), answer.place).bind(partial(self._control, answer)) for answer in answers)
            return combined(kind, record, controls).bind(
                lambda kind, record, controls: self._built("field_node", {"type": kind, "record": ctypes.addressof(record), "controls": controls}, place).map(lambda node: _keeping(node, record))
            )

        match field:
            case Native(native=ctypes.Structure() as held):
                return built(type(held).__name__, Ok(held), ())
            case {"stage": str(stage), "values": dict() as values}:
                return built(stage, Ok(self._seeded(stage, Preset(name=stage, values=values))), ())
            case {"stage": str(stage), **stated} if stage in self.listing.interface.records:
                plain, answers = self._parted(stage, {str(name): value for name, value in stated.items()}, names, place)
                return built(stage, self._built(stage, plain, place), answers)
            case _:
                return Error(Fault.of(Reason.OUTSIDE, place, field, member="a field with its stage, a volume or the name of a field"))

    def _control(self, answer: _Answer, field: int, /) -> Outcome[ctypes.Structure]:
        """Builds the control that writes a field's answer into a record."""
        where = {"offset": answer.offset, "lanes": answer.lanes, "scalar": answer.scalar, "rows": answer.rows, "row": answer.row}

        def controlled(follows: _Follows, /) -> Outcome[ctypes.Structure]:
            knots = tuple({"at": at, "value": (*(value if isinstance(value, tuple) else (value,)), 0.0, 0.0, 0.0)[:4]} for at, value in follows.knots)
            response = {"blend": follows.blend, "measure": follows.measure, **({"knots": knots} if knots else {})}
            return self._built("field_control", {"field": field, "lane": follows.lane, "reach": follows.reach, "response": response, **where}, answer.place)

        return converted_value(_Follows, answer.place, dict(answer.follows)).bind(controlled)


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
        present = to_builtins(step(owner, last))
        numbers = tuple(map(round, lanes)) if all(isinstance(lane, int) for lane in (present if isinstance(present, tuple) else (present,))) else lanes
        held = numbers if isinstance(present, tuple) else numbers[0]
        if isinstance(owner, ctypes.Array):
            owner[int(last)] = held
        else:
            setattr(owner, last, held)


def _pointed(record: ctypes.Structure, /) -> object:
    return ctypes.pointer(record)


def _keeping(record: ctypes.Structure, *held: object) -> ctypes.Structure:
    """Keeps what a record names by a bare address for as long as the record lives."""
    record.kept = held
    return record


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
