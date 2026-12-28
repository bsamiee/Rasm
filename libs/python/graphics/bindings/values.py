"""Native records from plain values and back, on any machine that has the listing of a library."""

from collections.abc import Buffer, Callable, Iterable, Mapping, Sequence
import ctypes
from functools import cache, cached_property, partial, reduce
from itertools import chain, groupby, starmap, takewhile
import math
from pathlib import Path
import re
from types import MappingProxyType
from typing import Final, Protocol, runtime_checkable, Self

from expression import Error, Ok
import msgspec
import numpy

from rasm.bindings.listing import Control, Description, Field, Listing, named, NativeType, Preset, Record, Signature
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


class _Answer(msgspec.Struct, frozen=True):
    """A number a field answers: what it follows, where it stands in what the caller wrote, and where in the record or in the entry of a list, as a control states that."""

    follows: Mapping[str, object]
    place: str
    target: Mapping[str, object]


class _Types(msgspec.Struct, frozen=True, eq=False):
    """C types of one set of declarations, `structure` by record, `native` by type and pointer depth and `function` by signature."""

    structure: Callable[[str], type[ctypes.Structure]]
    native: Callable[[NativeType], "type[ctypes._CDataType]"]
    function: Callable[[Signature], "type[ctypes._CFunctionType]"]


class Records(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Builds the records of a library from its listing, with the library itself neither loaded nor needed.

    `resolved` reads text for the types whose names the declarations leave out, by type.
    """

    listing: Listing
    resolved: Mapping[str, Callable[[str], Outcome[object]]] = MappingProxyType({})

    @classmethod
    def read(cls, path: Path, /) -> Outcome[Self]:
        """Reads the listing of the library whose files share a folder and a name, on a machine that need not run it."""
        return Listing.read(path.with_suffix(".json")).map(lambda listing: cls(listing=listing))

    @cached_property
    def types(self) -> _Types:
        """C types of the declarations, as two of one name never fit each other."""
        return _types(self.listing.interface.records, self.listing.interface.scalars)

    def arguments(self, function: str, given: Mapping[str, object], place: str = "", /, *, first: int = 1) -> Outcome[tuple[object, ...]]:
        """Builds the arguments of a function from values by their names, those up to where it writes its answers.

        Args:
            function: Function by its name in the headers.
            given: Values as the members of a record take them.
            place: Where they stand in what the caller wrote, which each fault names.
            first: Arguments before them the caller has, the object it acts on if left out.

        Returns:
            Arguments in the function's order, or a fault for each name it does not have, each it lacks and each value it does not take.
        """
        stated = self.listing.interface.functions[function].parameters
        answers = sum(1 for _ in takewhile(lambda parameter: parameter.pointer > 1 and parameter.name not in given, reversed(stated)))
        parameters = {parameter.name: Field(name=parameter.name, type=parameter.type, pointer=parameter.pointer) for parameter in stated[first : len(stated) - answers]}

        def built(name: str, parameter: Field, /) -> Outcome[object]:
            if name not in given:
                return Error(Fault.of(Reason.UNMET, place or function, member=name))
            return self._stored(parameter, None, given[name], f"{place}.{name}" if place else name)

        unknown = accumulated(named(parameters, name, place or function) for name in given if name not in parameters)
        return unknown.bind(lambda _: accumulated(starmap(built, parameters.items())))

    def record(self, kind: str, values: Mapping[str, object], place: str = "", /) -> Outcome[ctypes.Structure]:
        """Builds a record from values by member, which keeps the records its pointers reach.

        A value is a number, a sequence of lanes, the name of a case, a mapping for a record or the name of
        its preset, a sequence of those for a list, an array for a pointer, whose memory the library reads or
        fills, or a `Native`. A list sets the count its record holds beside it. Text at `base` names the preset
        the rest starts from, the first of the record where none is named, and `None` there starts from none.

        In a scene that takes fields, `{"field": ..., "lane": "x", "knots": [[at, value], ...]}` stands for a number
        that follows one from place to place and in time, `value` what it is without. The field is a mapping with its
        `stage`, a `Volume`, or the name of one the scene states under `fields`. A list whose entries are of many kinds,
        as the forces on particles, takes mappings with a `stage` too, whose numbers follow fields by name.

        Args:
            kind: Record by its native name.
            values: Values by member name.
            place: Where the record stands in what the caller wrote, which each fault names.

        Returns:
            Record, or a fault for each name the record does not hold, each value a member does not take and each number outside its limits.
        """
        records, started = self.listing.interface.records, self._based(kind, values)
        members = records[kind].members
        graph = next((name for name, member in members.items() if member.type in records and {"fields", "controls"} <= records[member.type].members.keys()), None)
        lists = {name: member for name, member in members.items() if member.type == "field_node" and "controls" not in members}
        return self._followed(kind, graph, lists, started, place) if graph is not None or lists else self._built(kind, started, place)

    def rows(self, kind: str, /) -> "numpy.dtype[numpy.generic]":
        """Type of an array whose rows are records or numbers of a kind, each vector of a record one member with its lanes."""
        layout = self.listing.interface.records.get(kind)
        if layout is None:
            return numpy.dtype(self.listing.interface.scalars[kind])
        parts = [numpy.dtype((self.rows(field.type), (field.count,) if field.count > 1 else ())) for field in layout.fields]
        names = [field.name for field in layout.fields]
        if names == list("xyzw")[: len(names)]:
            return numpy.dtype((parts[0], (len(parts),)))
        return numpy.dtype({"names": names, "formats": parts, "offsets": [field.offset for field in layout.fields], "itemsize": layout.size or 0})

    def _described(self, kind: str, /) -> Description:
        return self.listing.descriptions.get(kind, Description(name=kind))

    def _based(self, kind: str, values: Mapping[str, object] | str, /) -> Mapping[str, object]:
        """States the preset a record starts from, the first where the caller names none."""
        if isinstance(values, str):
            return {"base": values}
        first = next(iter(self._described(kind).settings), None)
        return values if first is None or "base" in values else {"base": first.name, **values}

    def _built(self, kind: str, values: Mapping[str, object], place: str, /) -> Outcome[ctypes.Structure]:
        base, stated = values.get("base"), {name: value for name, value in values.items() if name != "base"}
        started = named(self._described(kind).presets, base, place or kind).map(partial(self._seeded, kind)) if isinstance(base, str) else self._cleared(kind, place or kind)
        return started.bind(lambda record: self._filled(kind, record, stated, place))

    def _cleared(self, kind: str, place: str, /) -> Outcome[ctypes.Structure]:
        """Returns a record with every control at its start, its parts as they start."""
        record, controls = self.types.structure(kind)(), self._described(kind).parameters
        _place(record, {control.path: (control.start,) * control.lanes for control in controls if control.outside(0.0)})
        parts = {control.path: control.part for control in controls if control.kind == "part" and control.part is not None and control.count is None}
        return accumulated(self._built(part, self._based(part, {}), place).map(partial(setattr, record, path)) for path, part in parts.items()).map(lambda _: record)

    def _seeded(self, kind: str, preset: Preset, /) -> ctypes.Structure:
        record = self.types.structure(kind)()
        _place(record, preset.values)
        return record

    def _filled(self, kind: str, record: ctypes.Structure, values: Mapping[str, object], place: str, /) -> Outcome[ctypes.Structure]:
        members, controls = self.listing.interface.records[kind].members, self._described(kind).controls

        def filled(name: str, value: object, /) -> Outcome[None]:
            at = f"{place}.{name}" if place else name

            def assigned(held: object, /) -> Outcome[None]:
                member = members[name]
                try:
                    setattr(record, name, held)
                except (TypeError, ValueError, RuntimeError, OverflowError) as error:
                    return Error(Fault.of(Reason.OUTSIDE, at, f"{value!r}. {error}", member=member.type))
                if isinstance(value, list | tuple) and (counter := _counter(members, member, self.listing.interface.records)) is not None and counter not in values:
                    setattr(record, counter, len(value))
                return Ok(None)

            stored = named(members, name, place or kind).bind(lambda member: self._stored(member, getattr(record, name), value, at))
            return stored.bind(lambda held: _within(controls.get(name), held, at)).bind(assigned)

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
            case numpy.ndarray() if member.pointer:
                if not value.flags.c_contiguous or not _laid(value, member, layout, interface.scalars):
                    return Error(Fault.of(Reason.OUTSIDE, place, value.dtype, member=f"an array of {member.type} without gaps"))
                element = msgspec.structs.replace(member, pointer=member.pointer - 1)
                return Ok(value.ctypes.data_as(ctypes.c_void_p if member.type == "void" else ctypes.POINTER(self.types.native(element))))
            case Callable() if isinstance(value, Buffer):
                return Ok(ctypes.c_void_p.from_buffer_copy(value).value)
            case str() if member.type in self.resolved:
                return self.resolved[member.type](value)
            case str() if member.type in interface.cases:
                return named(interface.cases[member.type], value, place)
            case str() if member.type == "char" and member.pointer:
                return Ok(value.encode())
            case str() if layout is not None and member.count <= 1 and self._described(member.type).settings:
                return self._stored(member, None, {"base": value}, place)
            case int() | float() if interface.scalars.get(member.type) == "float16":
                return Ok(int(numpy.float16(value).view(numpy.uint16)))
            case float() if numpy.dtype(interface.scalars.get(member.type, "float32")).kind in "iu" and math.isfinite(value) and abs(value - round(value)) < 1e-6:
                return Ok(round(value))
            case Mapping() if layout is not None and member.count <= 1:
                stated = _members(value)
                if member.pointer or "base" in stated or not isinstance(present, ctypes.Structure):
                    return self.record(member.type, stated, place).map(lambda record: ctypes.pointer(record) if member.pointer else record)
                return self._filled(member.type, type(present).from_buffer_copy(present), stated, place)
            case list() | tuple() if member.type in interface.cases and not member.pointer:
                single = msgspec.structs.replace(member, count=1)
                held = accumulated(self._stored(single, None, name, f"{place}[{index}]") for index, name in enumerate(value))
                return held if member.count > 1 else held.map(lambda bits: sum({bit for bit in bits if isinstance(bit, int)}))
            case list() | tuple() if layout is not None and not member.pointer and member.count <= 1 and _lists(layout):
                return self.record(member.type, {_lists(layout)[0]: value}, place)
            case list() | tuple() if member.pointer or (layout is not None and member.count > 1):
                return self._rows(member, value, place)
            case list() | tuple() if layout is not None and present is None:
                lanes = dict(zip(layout.members, value, strict=False))
                return self.record(member.type, lanes, place) if len(lanes) == len(value) else Error(Fault.of(Reason.OUTSIDE, place, value, member=member.type))
            case list() | tuple():
                return Ok(_lanes(value))
            case _:
                return Ok(value)

    def _rows(self, member: Field, rows: Sequence[object], place: str, /) -> Outcome[object]:
        """Builds the entries of a list as one array."""
        if not member.pointer and len(rows) > member.count:
            return Error(Fault.of(Reason.OUTSIDE, place, len(rows), member=f"{member.count} entries"))
        single = msgspec.structs.replace(member, pointer=max(member.pointer - 1, 0), count=1)
        nested = not single.pointer and member.type in self.listing.interface.records

        def entry(index: int, row: object, /) -> Outcome[object]:
            at = f"{place}[{index}]"
            fits = self._stored(single, None, row, at)
            return fits.filter_with(lambda held: not nested or isinstance(held, ctypes.Structure | tuple), lambda _: Fault.of(Reason.OUTSIDE, at, row, member=member.type))

        size = len(rows) if member.pointer else member.count
        return accumulated(starmap(entry, enumerate(rows))).map(lambda entries: (self.types.native(single) * size)(*entries))

    # --- [FIELDS]

    def _followed(self, kind: str, graph: str | None, lists: Mapping[str, Field], values: Mapping[str, object], place: str, /) -> Outcome[ctypes.Structure]:
        """Builds a scene with the fields its numbers follow, those it states by name first, and with its lists of nodes."""
        at = f"{place}." if place else ""
        if not isinstance(stated := values.get("fields", {}), Mapping):
            return Error(Fault.of(Reason.OUTSIDE, f"{at}fields", stated, member="fields by the names that numbers follow them by"))
        shared = _members(stated)
        names = {name: number for number, name in enumerate(shared, 1)}
        plain, answers = self._parted(kind, {name: value for name, value in values.items() if name != "fields" and name not in lists}, names, place)
        own = tuple(answer for answer in answers if not isinstance(answer.follows["field"], str))
        fields = (*((f"{place or kind}.fields.{name}", field) for name, field in shared.items()), *((answer.place, answer.follows["field"]) for answer in own))
        rows = {name: value if isinstance(value, list | tuple) else (value,) for name, value in values.items() if name in lists and name != "fields"}

        def joined(nodes: tuple[ctypes.Structure, ...], controls: tuple[ctypes.Structure, ...], listed: tuple[tuple[ctypes.Structure, ...], ...], /) -> Outcome[ctypes.Structure]:
            held = {name: entries for name, entries in (("fields", nodes), ("controls", controls)) if entries}
            given = {**plain, **dict(zip(rows, listed, strict=True)), **({graph: held} if graph is not None and held else held)}
            return self._built(kind, given, place).map(lambda record: _keeping(record, nodes, controls, listed))

        return combined(
            accumulated(self._node(Field(name="fields"), field, names, at) for at, field in fields),
            accumulated(Error(Fault.of(Reason.OUTSIDE, answer.place, answer.follows["field"], member="a number alone")) if graph is None else self._control(names, own, answer) for answer in answers),
            accumulated(accumulated(self._node(lists[name], entry, names, f"{at}{name}[{index}]") for index, entry in enumerate(entries)) for name, entries in rows.items()),
        ).bind(joined)

    def _parted(self, kind: str, values: Mapping[str, object], names: Mapping[str, int], place: str, first: int = 0, rows: int = 0, row: int = 0, /) -> tuple[dict[str, object], tuple[_Answer, ...]]:
        """Takes the numbers that follow a field out of values, those of a preset included, for a record that starts at `first` in the one it lies in, as entry `row` of its list `rows`.

        Returns:
            Values with the number of a named field in the place of its name, and what each number taken out follows.
        """
        interface = self.listing.interface
        records, members = interface.records, interface.records[kind].members

        def answer(member: Field, lane: int | None, follows: Mapping[str, object], at: str, /) -> _Answer:
            layout = records.get(member.type)
            kinds = tuple(field.type for field in layout.fields) if layout is not None else (member.type,) * member.count
            scalar = interface.scalars[kinds[0]]
            offset = first + member.offset + (lane or 0) * numpy.dtype(scalar).itemsize
            return _Answer(follows, at, {"offset": offset, "lanes": len(kinds) if lane is None else 1, "scalar": scalar, "rows": rows, "row": row})

        def part(name: str, value: object, /) -> tuple[object, tuple[_Answer, ...]]:
            member, at = members.get(name), f"{place}.{name}" if place else name
            if member is None:
                return value, ()
            layout, offset = records.get(member.type), first + member.offset
            match value:
                case str() if value in names and layout is None and member.type not in interface.cases:
                    return names[value], ()
                case {"field": _} if layout is None or "field" not in layout.members:
                    return value.get("value"), (answer(member, None, _members(value), at),)
                case str() | Mapping() if layout is not None and not member.pointer and member.count <= 1:
                    return self._parted(member.type, self._based(member.type, value) if isinstance(value, str) else _members(value), names, at, offset, rows, row)
                case list() | tuple() if layout is not None and (member.pointer or member.count > 1 or _lists(layout)):
                    kind, size = (member.type, 0) if member.pointer else (layout.members[_lists(layout)[0]].type, 0) if _lists(layout) else (member.type, layout.size or 0)

                    def entry(index: int, held: object, /) -> tuple[object, tuple[_Answer, ...]]:
                        stands = (offset + index * size, rows, row) if size else (0, offset + 1, index)
                        return (
                            self._parted(kind, self._based(kind, held if isinstance(held, str) else _members(held)), names, f"{at}[{index}]", *stands)
                            if isinstance(held, str | Mapping)
                            else (held, ())
                        )

                    return _joined(starmap(entry, enumerate(value)))
                case list() | tuple():
                    return _joined((item.get("value", 0.0), (answer(member, lane, _members(item), f"{at}[{lane}]"),)) if isinstance(item, Mapping) else (item, ()) for lane, item in enumerate(value))
                case _:
                    return value, ()

        parts = {name: part(name, value) for name, value in values.items()}
        preset = self._described(kind).presets.get(str(values.get("base")))
        kept = {} if preset is None else {path: follows for path, follows in preset.follows.items() if next(_STEP.finditer(path))[0] not in values}
        looks = tuple(answer(members[name], int(lane[0]) if lane else None, follows, f"{place}.{path}") for path, follows in kept.items() for name, *lane in (_STEP.findall(path),))
        return {name: value for name, (value, _) in parts.items() if value is not None}, (*looks, *chain.from_iterable(answers for _, answers in parts.values()))

    def _node(self, member: Field, held: object, names: Mapping[str, int], place: str, /) -> Outcome[ctypes.Structure]:
        """Builds an entry of a list of nodes, whose own numbers can follow the fields stated by name before it."""

        def built(stage: str, record: Outcome[ctypes.Structure], answers: tuple[_Answer, ...], /) -> Outcome[ctypes.Structure]:
            number = named(self.listing.interface.kinds[member.kinds] if member.record is None else {member.record: 0}, stage, place)
            return combined(number, record, accumulated(map(partial(self._control, names, ()), answers))).bind(
                lambda number, record, controls: self._built("field_node", {"type": number, "record": ctypes.addressof(record), "controls": controls}, place).map(lambda node: _keeping(node, record))
            )

        match held:
            case Native(native=ctypes.Structure() as native):
                return built(type(native).__name__, Ok(native), ())
            case {"stage": str(stage), "values": Mapping() as values}:
                return built(stage, converted_value(Preset, place, {"name": stage, "values": values}).map(partial(self._seeded, stage)), ())
            case Mapping() if (stage := str(held.get("stage", member.record))) in self.listing.interface.records:
                stated = {name: value for name, value in _members(held).items() if name != "stage"}
                plain, answers = self._parted(stage, self._based(stage, stated), names, place)
                return built(stage, self._built(stage, plain, place), answers)
            case _:
                return Error(Fault.of(Reason.OUTSIDE, place, held, member="a mapping with its stage, a volume or the name of a field"))

    def _control(self, names: Mapping[str, int], own: tuple[_Answer, ...], answer: _Answer, /) -> Outcome[ctypes.Structure]:
        """Builds the control that writes a field's answer into a record, the field one stated by name or that of an answer with its own."""

        def controlled(field: int, follows: _Follows, /) -> Outcome[ctypes.Structure]:
            knots = tuple({"at": at, "value": (*(value if isinstance(value, tuple) else (value,)), 0.0, 0.0, 0.0)[:4]} for at, value in follows.knots)
            response = {"blend": follows.blend, "measure": follows.measure, **({"knots": knots} if knots else {})}
            return self._built("field_control", {"field": field, "lane": follows.lane, "reach": follows.reach, "response": response, **answer.target}, answer.place)

        number = Ok(len(names) + 1 + own.index(answer)) if answer in own else named(names, str(answer.follows["field"]), answer.place)
        return combined(number, converted_value(_Follows, answer.place, dict(answer.follows))).bind(controlled)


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


def _members(value: object, /) -> dict[str, object]:
    """Reads what a caller states by name, nothing from what is no mapping."""
    return {str(name): held for name, held in value.items()} if isinstance(value, Mapping) else {}


def _lanes(value: Sequence[object], /) -> tuple[object, ...]:
    """Freezes nested sequences, as a C vector or matrix takes tuples alone."""
    return tuple(_lanes(lane) if isinstance(lane, list | tuple) else lane for lane in value)


def _numbers(value: object, /) -> tuple[float, ...]:
    match value:
        case tuple():
            return tuple(chain.from_iterable(map(_numbers, value)))
        case int() | float() if not isinstance(value, bool):
            return (float(value),)
        case _:
            return ()


def _within(control: Control | None, value: object, place: str, /) -> Outcome[object]:
    """Keeps a value whose numbers lie within the limits of its control."""
    broken = () if control is None else tuple(filter(control.outside, _numbers(value)))[:1]
    if control is None or not broken:
        return Ok(value)
    limits = " to ".join("any" if limit is None else f"{limit:g}" for limit in (control.least, control.most))
    return Error(Fault.of(Reason.OUTSIDE, place, broken[0], member=f"{limits} {control.code}" if control.code != "1" else limits))


def _place(record: ctypes.Structure, values: Mapping[str, tuple[float | None, ...]], /) -> None:
    """Writes lanes at paths inside a record, a number in brackets counting the entries of an array."""

    def step(held: object, name: str, /) -> object:
        return held[int(name)] if isinstance(held, ctypes.Array) else getattr(held, name)

    for path, stated in values.items():
        lanes = tuple(math.inf if lane is None else lane for lane in stated)
        *steps, last = _STEP.findall(path)
        owner = reduce(step, steps, record)
        present = to_builtins(step(owner, last))
        numbers = tuple(map(round, lanes)) if all(isinstance(lane, int) for lane in (present if isinstance(present, tuple) else (present,))) else lanes
        held = numbers if isinstance(present, tuple) else numbers[0]
        if isinstance(owner, ctypes.Array):
            owner[int(last)] = held
        else:
            setattr(owner, last, held)


def _keeping(record: ctypes.Structure, *held: object) -> ctypes.Structure:
    """Keeps what a record names by a bare address for as long as the record lives."""
    record.kept = held
    return record


# --- [LISTS]


def _laid(value: numpy.ndarray, member: Field, layout: Record | None, scalars: Mapping[str, str], /) -> bool:
    """Whether the rows of an array are the entries a pointer reads, field by field or lane by lane."""
    if value.dtype.fields is not None:
        return layout is not None and value.itemsize == layout.size and {name: row[1] for name, row in value.dtype.fields.items()} == {field.name: field.offset for field in layout.fields}
    lanes = {member.type} if layout is None else {field.type for field in layout.fields}
    return all(value.dtype == scalars.get(lane, value.dtype) for lane in lanes) and (layout is None or value.ndim < 2 or value.itemsize * value.shape[-1] == layout.size)


def _joined(entries: Iterable[tuple[object, tuple[_Answer, ...]]], /) -> tuple[tuple[object, ...], tuple[_Answer, ...]]:
    """Joins what the entries of a list hold, and what their numbers follow."""
    held = tuple(entries)
    return tuple(value for value, _ in held), tuple(chain.from_iterable(answers for _, answers in held))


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


def _types(records: Mapping[str, Record], scalars: Mapping[str, str], /) -> _Types:
    """Builds ctypes types from declarations, each record once."""

    def native(value: NativeType, /) -> "type[ctypes._CDataType]":
        name, depth = value.type, value.pointer
        if depth and name in {"void", "char"}:
            kind, depth = ctypes.c_void_p if name == "void" else ctypes.c_char_p, depth - 1
        else:
            plain = {"char": ctypes.c_char, "size_t": ctypes.c_size_t, "bool": ctypes.c_bool}.get(name)
            kind = plain or (structure(name) if name in records else numpy.ctypeslib.as_ctypes_type({"float16": "uint16"}.get(scalars[name], scalars[name])))
        return reduce(lambda element, _: ctypes.POINTER(element), range(depth), kind)

    def function(signature: Signature, /) -> "type[ctypes._CFunctionType]":
        result = None if signature.result == NativeType(type="void", pointer=0) else native(signature.result)
        return ctypes.CFUNCTYPE(result, *map(native, signature.parameters))

    def member(field: Field, /) -> "type[ctypes._CDataType]":
        kind = native(field)
        return kind * field.count if field.count > 1 else kind

    @cache
    def structure(name: str, /) -> type[ctypes.Structure]:
        record = records[name]
        members = [[(field.name, member(field)) for field in fields] for _, fields in groupby(record.fields, key=lambda field: field.offset)]
        unions = {f"at_{index}": type(f"{name}_{index}", (ctypes.Union,), {"_fields_": fields}) for index, fields in enumerate(members) if len(fields) > 1}
        fields = [(f"at_{index}", unions[f"at_{index}"]) if len(fields) > 1 else fields[0] for index, fields in enumerate(members)]
        return type(name, (ctypes.Structure,), {} if record.size is None else {"_align_": record.alignment, "_anonymous_": tuple(unions), "_fields_": fields})

    return _Types(structure=structure, native=native, function=function)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Native", "Records", "to_builtins"]
