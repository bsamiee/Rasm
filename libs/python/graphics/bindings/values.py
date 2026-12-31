"""Native records from plain values and back, on any machine that has the listing of a library."""

from collections.abc import Buffer, Callable, Mapping, Sequence
import ctypes
from dataclasses import dataclass, field
from functools import cache, cached_property, partial, reduce
from itertools import batched, chain, groupby, starmap, takewhile
import math
import operator
from pathlib import Path
from types import MappingProxyType
from typing import Protocol, runtime_checkable, Self

from expression import Error, Ok
import msgspec
import numpy

from rasm.bindings.listing import Control, Description, Field, Listing, NativeType, Preset, Signature
from rasm.records.faults import accumulated, combined, converted_value, Fault, named, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------


@runtime_checkable
class Native(Protocol):
    """Value a record takes in its native form, as a texture gives its address and a solver its handle."""

    @property
    def native(self) -> object:
        """Address, handle or record that fills the member, valid while this value lives."""


@dataclass(slots=True, eq=False)
class _Fields:
    """Fields the numbers of one record follow, in the order they are read, and the controls that write their answers, `None` where it holds none."""

    names: dict[str, int] = field(default_factory=dict)
    nodes: list[ctypes.Structure] = field(default_factory=list)
    controls: list[ctypes.Structure] | None = field(default_factory=list)

    def add(self, node: ctypes.Structure, /) -> int:
        """Numbers a field after those before it."""
        self.nodes.append(node)
        return len(self.nodes)


class _Place(msgspec.Struct, frozen=True, eq=False):
    """Where a value stands in what the caller wrote, which each fault names, and in a record whose numbers can follow `fields`, as a control states that."""

    text: str = ""
    fields: _Fields | None = None
    offset: int = 0
    rows: int = 0
    row: int = 0

    def member(self, name: str, offset: int, /) -> "_Place":
        return msgspec.structs.replace(self, text=f"{self.text}.{name}" if self.text else name, offset=self.offset + offset)

    def entry(self, index: int, offset: int | None, /) -> "_Place":
        """Finds an entry by its offset, `None` in a list that lies outside the record."""
        text = f"{self.text}[{index}]"
        return msgspec.structs.replace(self, text=text, offset=0, rows=self.offset + 1, row=index) if offset is None else msgspec.structs.replace(self, text=text, offset=self.offset + offset)


class Records(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Builds the records of a library from its listing, with the library itself neither loaded nor needed."""

    listing: Listing

    @classmethod
    def read(cls, path: Path, /) -> Outcome[Self]:
        """Reads the listing of the library whose files share a folder and a name, on a machine that need not run it."""
        return Listing.read(path.with_name(f"{path.name}.json")).map(lambda listing: cls(listing=listing))

    @cached_property
    def structure(self) -> Callable[[str], type[ctypes.Structure]]:
        """Looks up the ctypes class of a record by name. Each listing owns one class per record, shared by all its calls."""

        @cache
        def declared(name: str, /) -> type[ctypes.Structure]:
            record = self.listing.interface.records[name]
            members = [
                [(field.name, kind * field.count if field.count > 1 else kind) for field in fields for kind in (self.ctype(field),)]
                for _, fields in groupby(record.fields, key=lambda field: field.offset)
            ]
            unions = {f"at_{index}": type(f"{name}_{index}", (ctypes.Union,), {"_fields_": fields}) for index, fields in enumerate(members) if len(fields) > 1}
            fields = [(f"at_{index}", unions[f"at_{index}"]) if len(fields) > 1 else fields[0] for index, fields in enumerate(members)]
            return type(name, (ctypes.Structure,), {} if record.size is None else {"_align_": record.alignment, "_anonymous_": tuple(unions), "_fields_": fields})

        return declared

    def ctype(self, value: NativeType, /) -> "type[ctypes._CDataType]":
        """Returns the ctypes class of a native type at its declared pointer depth."""
        interface, name, depth = self.listing.interface, value.type, value.pointer
        if depth and name in {"void", "char"}:
            kind, depth = ctypes.c_void_p if name == "void" else ctypes.c_char_p, depth - 1
        else:
            plain = {"char": ctypes.c_char, "size_t": ctypes.c_size_t, "bool": ctypes.c_bool}.get(name)
            kind = plain or (self.structure(name) if name in interface.records else numpy.ctypeslib.as_ctypes_type(interface.scalars[name].replace("float16", "uint16")))
        return reduce(lambda element, _: ctypes.POINTER(element), range(depth), kind)

    def function(self, signature: Signature, /) -> "type[ctypes._CFunctionType]":
        """Returns the C calling convention, result and arguments of a listed function as one ctypes class."""
        result = None if signature.result == NativeType(type="void", pointer=0) else self.ctype(signature.result)
        return ctypes.CFUNCTYPE(result, *map(self.ctype, signature.parameters))

    def arguments(self, function: str, given: Mapping[str, object], place: str = "", /, *, first: int = 1) -> Outcome[tuple[object, ...]]:
        """Builds the arguments of a function from values by their names, those up to where it writes its answers.

        Args:
            function: Function by its name in the headers.
            given: Values as the members of a record take them.
            place: Where they stand in what the caller wrote, which each fault names.
            first: Arguments before them the caller has, the object it acts on if left out.

        Returns:
            Arguments in the function's order, or a fault for a function the library lacks, each name it does not have, each it lacks and each value it does not take.
        """

        def built(signature: Signature, /) -> Outcome[tuple[object, ...]]:
            stated, subject = signature.parameters, place or function
            answers = sum(1 for _ in takewhile(lambda parameter: parameter.pointer > 1 and parameter.name not in given, reversed(stated)))
            parameters = {parameter.name: parameter for parameter in stated[first : len(stated) - answers]}
            unknown = (named(subject, name, parameters) for name in given if name not in parameters)
            values = (
                self._stored(parameter, None, given[name], _Place(place).member(name, 0)) if name in given else Error(Fault.of(Reason.UNMET, subject, member=name))
                for name, parameter in parameters.items()
            )
            return accumulated(chain(unknown, values))

        return named(place or "library", function, self.listing.interface.functions).bind(built)

    def record(self, kind: str, values: Mapping[str, object], place: str = "", /) -> Outcome[ctypes.Structure]:
        """Builds a record from values by member, which keeps the records its pointers reach.

        A value is a number, a sequence of lanes, the name of a case, a mapping for a record or the name of
        its preset, a sequence of those for a list, an array for a pointer, whose memory the library reads or
        fills, or a `Native`. A list sets the count its record holds beside it, and `None` leaves a member as it
        stands. Text at `base` names the preset the rest starts from, the first of the record where none is named,
        and `None` there starts from none.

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
        return self._record(kind, values, _Place(place))

    def rows(self, kind: str, /) -> "numpy.dtype[numpy.generic[object]]":
        """Type of an array whose rows are records or numbers of a kind, each vector of a record one member with its lanes."""
        if kind not in self.listing.interface.records:
            return numpy.dtype(self.listing.interface.scalars[kind])
        row = self.structured(kind)
        names = row.names or ()
        if names and names == tuple("xyzw")[: len(names)] and all(row[name] == row[0] for name in names) and row.itemsize == row[0].itemsize * len(names):
            return numpy.dtype((row[0], (len(names),)))
        return row

    @cached_property
    def structured(self) -> "Callable[[str], numpy.dtype[numpy.void]]":
        """Looks up a record's array dtype by name, keeping the declared member offsets and row size."""

        @cache
        def declared(kind: str, /) -> "numpy.dtype[numpy.void]":
            layout = self.listing.interface.records[kind]
            parts = [numpy.dtype((self.rows(member.type), (member.count,) if member.count > 1 else ())) for member in layout.fields]
            return numpy.dtype({"names": [member.name for member in layout.fields], "formats": parts, "offsets": [member.offset for member in layout.fields], "itemsize": layout.size or 0})

        return declared

    # --- [PRESETS]

    def _described(self, kind: str | None, /) -> Description:
        return self.listing.descriptions.get(kind or "") or Description(name=kind or "")

    def _standing(self, kind: str, values: object, at: _Place, /) -> Outcome[Mapping[str, object]]:
        """States every value of a record: those the caller wrote, over the preset it starts from or over what its controls start at."""
        if isinstance(values, Preset):
            return Ok(values.stated)
        described = self._described(kind)
        stated = {"base": values} if isinstance(values, str) else _members(values)
        base = stated.pop("base", next(iter(described.presets), None))
        start: Outcome[Mapping[str, object]] = Ok(self._start(described)) if base is None else named(at.text or kind, str(base), described.presets).map(lambda preset: preset.stated)
        return start.map(lambda held: self._over(kind, held, stated))

    def _start(self, described: Description, /) -> Mapping[str, object]:
        """Has each control that refuses 0 start where it can, and each part as it starts."""
        numbers = {control.path: (control.start,) * control.lanes * (control.count or 1) for control in described.parameters if control.outside(0.0)}
        parts = {control.path: {"base": next(iter(self._described(control.part).presets), None)} for control in described.parameters if control.kind == "part" and control.count is None}
        return {name: value for name, value in {**numbers, **parts}.items() if described.stands(name, {})}

    def _over(self, kind: str | None, held: Mapping[str, object], stated: Mapping[str, object], /) -> Mapping[str, object]:
        """Lays values over others, member by member, without the count of a list another replaces and the body of a union whose case another takes."""
        described, layout = self._described(kind), self.listing.interface.records.get(kind or "")
        counted = {layout.counters.get(name) for name, value in stated.items() if layout is not None and isinstance(value, list | tuple)} - stated.keys()

        def laid(name: str, value: object, /) -> object:
            control = described.controls.get(name)
            match held.get(name), value:
                case Mapping() as before, Mapping() if "base" not in value:
                    return self._over(None if control is None else control.part, _members(before), _members(value))
                case (int() | float() | tuple()) as before, {"field": _}:
                    return {"value": before, **_members(value)}
                case _:
                    return value

        values = {**held, **stated}
        kept = {name: value for name, value in held.items() if name not in counted and described.stands(name, values)}
        return {**kept, **{name: laid(name, value) for name, value in stated.items()}}

    # --- [RECORDS]

    def _record(self, kind: str, values: object, at: _Place, /) -> Outcome[ctypes.Structure]:
        if at.fields is None:
            records = self.listing.interface.records
            members = records[kind].members
            graph = next((name for name, member in members.items() if member.type in records and {"fields", "controls"} <= records[member.type].members.keys()), None)
            if graph is not None:
                return self._followed(kind, values, at.text, _Fields(), lambda record, held: self._filled(record, {graph: held}, at))
            if "controls" not in members and any(member.type == "field_node" for member in members.values()):
                return self._followed(kind, values, at.text, _Fields(controls=None), lambda record, held: self._filled(record, held, at))
        return self._standing(kind, values, at).bind(lambda stated: self._filled(self.structure(kind)(), stated, at))

    def _filled(self, record: ctypes.Structure, values: Mapping[str, object], at: _Place, /) -> Outcome[ctypes.Structure]:
        """Writes values into a record, which stands where its parent holds it."""
        kind = type(record).__name__
        layout, controls = self.listing.interface.records[kind], self._described(kind).controls

        def filled(name: str, value: object, /) -> Outcome[None]:
            member, control = layout.members[name], controls.get(name)
            inside = at.member(name, member.offset)
            held = value.get("field", value) if control is not None and control.kind == "field" and isinstance(value, Mapping) else value
            if control is not None and (found := _outside(control, held)) is not None:
                limits = " to ".join("any" if limit is None else f"{limit:g}" for limit in (control.least, control.most))
                return Error(Fault.of(Reason.OUTSIDE, inside.text, found, member=f"{limits} {control.code}" if control.code != "1" else limits))
            return self._stored(member, getattr(record, name), held, inside).bind(partial(_assigned, record, name, member, inside.text))

        lanes = {str(index): name for index, name in enumerate(layout.members)} if any(map(str.isdecimal, values)) else {}
        known = {
            name: (value,) if member.type == "field_node" and not isinstance(value, list | tuple) else value
            for step, value in values.items()
            if (member := layout.members.get(name := lanes.get(step, step))) is not None
        }
        counted = {name: self._entries(layout.members[name].type, value) for name, value in known.items() if name in layout.counters and isinstance(value, list | tuple)}
        counts = {layout.counters[name]: len(entries) for name, entries in counted.items()}
        unknown = (named(at.text or kind, name, layout.members) for name in values if name not in layout.members and name not in lanes)
        return accumulated(chain(unknown, starmap(filled, {**counts, **known, **counted}.items()))).map(lambda _: record)

    def _stored(self, member: Field, present: object, value: object, at: _Place, /) -> Outcome[object]:
        """Turns a value into what the member's C type takes, `None` where a record already stands there and was filled in place."""
        interface = self.listing.interface
        layout, cases, scalar = interface.records.get(member.type), interface.cases.get(member.type), numpy.dtype(interface.scalars.get(member.type, "float32"))
        listed, plain = member.pointer > 0 or member.count > 1, layout is None and member.pointer == 0
        match value:
            case int() | float() if plain and scalar == numpy.float16:
                return Ok(int(numpy.float16(value).view(numpy.uint16)))
            case float() if plain and scalar.kind in "iu" and math.isfinite(value) and abs(value - round(value)) < 1e-6:
                return Ok(round(value))
            case int() | float() | None:
                return Ok(value)
            case list() | tuple() if listed:
                return self._rows(member, self._entries(member.type, value), at)
            case Mapping() if member.count > 1 and all(map(str.isdecimal, rows := _members(value))):
                return self._rows(member, {int(index): row for index, row in rows.items()}, at, present)
            case list() | tuple() if cases is not None:
                return accumulated(self._stored(member, None, name, at.entry(index, 0)) for index, name in enumerate(value)).map(
                    lambda bits: reduce(operator.or_, (bit for bit in bits if isinstance(bit, int)), 0)
                )
            case list() | tuple() if layout is not None and (pointer := layout.entries) is not None:
                entries = self._entries(pointer.type, value)
                return self._rows(pointer, entries, at).map(lambda array: self.structure(member.type)(**{pointer.name: array, "count": len(entries)}))
            case list() | tuple() if layout is not None and len(value) <= len(layout.fields):
                made, places = self.structure(member.type)(), ((lane, held, at.entry(index, lane.offset)) for index, (lane, held) in enumerate(zip(layout.fields, value, strict=False)))
                return accumulated(self._stored(lane, None, held, place).bind(partial(_assigned, made, lane.name, lane, place.text)) for lane, held, place in places).map(lambda _: made)
            case list() | tuple() if layout is not None:
                return Error(Fault.of(Reason.OUTSIDE, at.text, value, member=member.type))
            case (single,):
                return self._stored(member, present, single, at)
            case {"field": _} if not member.pointer and (layout is None or "field" not in layout.members):
                return self._follow(at.fields or _Fields(controls=None), member, present, _members(value), at)
            case str() | Mapping() | Native() if at.fields is not None and plain and not listed and cases is None and scalar.kind in "iu":
                return self._field(at.fields, value, at)
            case _ if member.type == "field_node" and not listed and not isinstance(value, ctypes.Structure):
                return self._node(at.fields or _Fields(), member, value, at)
            case str() if cases is not None:
                return named(at.text, value, cases)
            case str() if member.type == "char" and member.pointer:
                return Ok(value.encode())
            case str() | Mapping() | Preset() if layout is not None and member.count <= 1:
                if isinstance(present, ctypes.Structure) and isinstance(value, Mapping) and "base" not in value:
                    return self._filled(present, _members(value), at).map(lambda _: None)
                return self._record(member.type, value, _Place(at.text) if member.pointer else at).map(lambda record: ctypes.pointer(record) if member.pointer else record)
            case numpy.ndarray() if member.pointer:
                if not value.flags.c_contiguous or not self._fits(value, member.type):
                    return Error(Fault.of(Reason.OUTSIDE, at.text, value.dtype, member=f"an array of {member.type} without gaps"))
                element = msgspec.structs.replace(member, pointer=member.pointer - 1)
                return Ok(value.ctypes.data_as(ctypes.c_void_p if member.type == "void" else ctypes.POINTER(self.ctype(element))))
            case bytes() if member.type == "void" and member.pointer == 1:
                return Ok(ctypes.cast(ctypes.c_char_p(value), ctypes.c_void_p))
            case Callable() if isinstance(value, Buffer):
                return Ok(ctypes.c_void_p.from_buffer_copy(value).value)
            case Native(native=ctypes.Structure() as held) | (ctypes.Structure() as held) if type(held).__name__ == member.type or (member.type == "void" and listed):
                own = held if member.type == "void" or isinstance(held, self.structure(member.type)) else self.structure(member.type).from_buffer_copy(held)
                return Ok(own if not member.pointer else ctypes.cast(ctypes.pointer(own), ctypes.c_void_p) if member.type == "void" else ctypes.pointer(own))
            case Native(native=native):
                return Ok(self.structure(member.type)(native) if isinstance(native, int) and layout is not None and not member.pointer else native)
            case _:
                return Ok(value)

    def _entries(self, kind: str, rows: Sequence[object], /) -> Sequence[object]:
        """Divides a list into its entries, plain numbers taken as the lanes of one record after another."""
        layout = self.listing.interface.records.get(kind)
        return tuple(batched(rows, len(layout.fields))) if layout is not None and layout.fields and rows and isinstance(rows[0], int | float) else rows

    def _rows(self, member: Field, entries: Mapping[int, object] | Sequence[object], at: _Place, present: object = None, /) -> Outcome[Buffer | None]:
        """Builds the entries of a list as one array, or fills those of a preset where they stand."""
        if not member.pointer and (len(entries) > member.count if isinstance(entries, Sequence) else max(entries, default=-1) >= member.count):
            return Error(Fault.of(Reason.OUTSIDE, at.text, len(entries), member=f"{member.count} entries"))
        single = msgspec.structs.replace(member, pointer=max(member.pointer - 1, 0), count=1)
        kind = self.ctype(single)
        existing = present if isinstance(present, ctypes.Array) else None
        held = (kind * (len(entries) if member.pointer else member.count))() if existing is None else existing

        def placed(index: int, row: object, /) -> Outcome[None]:
            inside = at.entry(index, None if member.pointer else index * ctypes.sizeof(kind))
            return self._stored(single, None if existing is None else existing[index], row, inside).bind(partial(_assigned, held, index, single, inside.text))

        rows = enumerate(entries) if isinstance(entries, Sequence) else entries.items()
        return accumulated(starmap(placed, rows)).map(lambda _: held if existing is None else None)

    def _fits(self, value: "numpy.typing.NDArray[numpy.generic[object]]", kind: str, /) -> bool:
        """Whether the rows of an array are the entries a pointer reads, member by member or lane by lane."""
        interface = self.listing.interface
        if kind not in interface.records and kind not in interface.scalars:
            return True
        rows = self.rows(kind)
        if value.dtype.fields is not None:
            return bool(value.dtype == rows)
        return _numbers(rows) == {value.dtype} and (kind in interface.scalars or value.ndim < 2 or value.itemsize * value.shape[-1] == rows.itemsize)

    # --- [FIELDS]

    def canvas(self, kind: str, values: Mapping[str, object], place: str, /) -> Outcome[tuple[ctypes.Structure, ctypes.Structure | None]]:
        """Pairs a drawing record with the field graph its controls follow."""

        def attached(record: ctypes.Structure, held: dict[str, object], /) -> Outcome[tuple[ctypes.Structure, ctypes.Structure | None]]:
            if not held:
                return Ok((record, None))
            return self._filled(self.structure("field_graph")(), held, _Place(place)).map(lambda graph: (record, graph))

        return self._followed(kind, values, place, _Fields(), attached)

    def _followed[T](self, kind: str, values: object, place: str, fields: _Fields, attach: Callable[[ctypes.Structure, dict[str, object]], Outcome[T]], /) -> Outcome[T]:
        """Number named fields before inline fields, then attach their controls."""
        stated = _members(values) if isinstance(values, Mapping) else values
        shared = stated.pop("fields", {}) if isinstance(stated, dict) else {}
        if not isinstance(shared, Mapping):
            return Error(Fault.of(Reason.OUTSIDE, _Place(place).member("fields", 0).text, shared, member="fields by the names that numbers follow them by"))

        def numbered(name: str, held: object, /) -> Outcome[None]:
            return self._field(fields, held, _Place(f"{place or kind}.fields.{name}", fields)).map(partial(fields.names.__setitem__, name))

        def joined(_: tuple[None, ...], record: ctypes.Structure, /) -> Outcome[T]:
            return attach(record, {name: tuple(rows) for name, rows in (("fields", fields.nodes), ("controls", fields.controls)) if rows is not None and rows})

        return combined(accumulated(starmap(numbered, _members(shared).items())), self._record(kind, stated, _Place(place, fields))).bind(joined)

    def _field(self, fields: _Fields, held: object, at: _Place, /) -> Outcome[int]:
        """Numbers the field a value names, or one it states in place."""
        return named(at.text, held, fields.names) if isinstance(held, str) else self._node(fields, Field(name="fields"), held, at).map(fields.add)

    def _node(self, fields: _Fields, member: Field, held: object, at: _Place, /) -> Outcome[ctypes.Structure]:
        """Builds an entry of a list of nodes, whose own numbers follow the fields before it."""
        controls = list[ctypes.Structure]()
        inside = _Place(at.text, _Fields(names=fields.names, nodes=fields.nodes, controls=controls))

        def numbered(stage: str, record: Callable[[], Outcome[ctypes.Structure]], /) -> Outcome[ctypes.Structure]:
            number = named(at.text, stage, self.listing.interface.kinds[member.kinds] if member.record is None else {member.record: 0})
            node = self.structure("field_node")()
            return number.bind(lambda number: record().bind(lambda record: self._filled(node, {"type": number, "record": record, "controls": tuple(controls)}, _Place(at.text))))

        match held:
            case Native(native=ctypes.Structure() as native):
                return numbered(type(native).__name__, lambda: Ok(native))
            case {"values": Mapping()}:
                stage = str(held.get("stage"))
                return numbered(stage, lambda: converted_value(Preset, at.text, {**_members(held), "name": stage}).bind(lambda preset: self._record(stage, preset, inside)))
            case Mapping():
                stage, stated = str(held.get("stage", member.record)), {name: value for name, value in _members(held).items() if name != "stage"}
                return numbered(stage, lambda: self._record(stage, stated, inside))
            case _:
                return Error(Fault.of(Reason.OUTSIDE, at.text, held, member="a mapping with its stage, a volume or the name of a field"))

    def _follow(self, fields: _Fields, member: Field, present: object, follows: Mapping[str, object], at: _Place, /) -> Outcome[object]:
        """Has a number follow a field, and gives what it is without. No response names the bits its own answer may take."""
        interface, controls = self.listing.interface, fields.controls
        if controls is None:
            return Error(Fault.of(Reason.OUTSIDE, at.text, follows["field"], member="a number alone"))
        lanes = tuple(lane.type for lane in interface.records[member.type].fields) if member.type in interface.records else (member.type,) * member.count
        response = {name: held for name, held in follows.items() if name in {"blend", "measure"}}
        others = {name: held for name, held in follows.items() if name not in {"field", "value", "knots", *response}}
        target = {"offset": at.offset, "lanes": len(lanes), "mask": 0, "scalar": interface.scalars[lanes[0]], "rows": at.rows, "row": at.row}
        control, outside = self.structure("field_control")(), _Place(at.text)

        def written(field: int, knots: tuple[tuple[float, float | tuple[float | None, ...]], ...], /) -> Outcome[ctypes.Structure]:
            points = tuple((place, tuple(math.inf if lane is None else lane for lane in held) if isinstance(held, tuple) else (held,)) for place, held in knots)
            return self._filled(control, {"field": field, "response": {**response, "knots": points}, **others, **target}, outside)

        knots = converted_value(tuple[tuple[float, float | tuple[float | None, ...]], ...], at.text, follows.get("knots", ()))
        without = self._stored(member, present, follows.get("value"), outside)
        return combined(combined(self._field(fields, follows["field"], at), knots).bind(written).map(controls.append), without).map(lambda _, held: held)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [VALUES]


def to_builtins(value: object, /) -> object:
    """Converts a native value to plain Python, a record to a mapping by member and a vector to its lanes."""
    match value:
        case ctypes.Structure() | ctypes.Union():
            names = _field_names(type(value))
            held = tuple(to_builtins(getattr(value, name)) for name in names)
            return held if names and names == tuple("xyzw")[: len(names)] else MappingProxyType(dict(zip(names, held, strict=True)))
        case ctypes.Array():
            return tuple(map(to_builtins, value))
        case _:
            return value


def _field_names(record: type[ctypes.Structure | ctypes.Union], /) -> tuple[str, ...]:
    anonymous = getattr(record, "_anonymous_", ())
    return tuple(
        member for name, field_type, *_ in record._fields_ for member in (_field_names(field_type) if name in anonymous and issubclass(field_type, ctypes.Structure | ctypes.Union) else (name,))
    )


def _members(value: object, /) -> dict[str, object]:
    """Reads what a caller states by name, nothing from what is no mapping."""
    return {str(name): held for name, held in value.items()} if isinstance(value, Mapping) else {}


def _outside(control: Control, value: object, /) -> float | None:
    """Returns the first lane outside the control's limits."""
    if isinstance(value, list | tuple):
        return next((found for lane in value if (found := _outside(control, lane)) is not None), None)
    return value if isinstance(value, int | float) and not isinstance(value, bool) and control.outside(value) else None


def _assigned(owner: Buffer, step: str | int, member: NativeType, place: str, held: object, /) -> Outcome[None]:
    """Writes a value where the C type takes it, and nothing for `None`."""
    try:
        if held is not None and isinstance(owner, ctypes.Array) and isinstance(step, int):
            owner[step] = held
        elif held is not None:
            setattr(owner, str(step), held)
    except (TypeError, ValueError, RuntimeError, OverflowError) as error:
        return Error(Fault.of(Reason.OUTSIDE, place, f"{held!r}. {error}", member=member.type))
    return Ok(None)


def _numbers(rows: "numpy.dtype[numpy.generic[object]]", /) -> "set[numpy.dtype[numpy.generic[object]]]":
    """Lists the number types a row is made of."""
    fields = () if rows.fields is None else tuple(held for held, *_ in rows.fields.values())
    return {rows.base} if not fields else set(chain.from_iterable(map(_numbers, fields)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Native", "Records", "to_builtins"]
