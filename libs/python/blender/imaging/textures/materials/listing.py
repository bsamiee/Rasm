"""Stages, fields, controls and surface properties of a compiled material shader library, decoded from the listing beside it."""

from collections.abc import Callable, Collection, Iterable, Iterator, Mapping
from enum import auto, StrEnum
from functools import cache, cached_property, reduce
from itertools import batched, chain, count, takewhile
import math
from pathlib import Path
import re
from types import MappingProxyType
from typing import Final, Literal, override, Self

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray

import rasm.bindings.listing
from rasm.bindings.listing import Choice, installed, Interface
from rasm.records.faults import accumulated, Fault, named, Outcome, Reason
from rasm.records.files import RecordFile
from rasm.records.iterables import grouped

# --- [VALUES] ---------------------------------------------------------------------------

SHIPPED: Final = Path(__file__).parent / "shaders" / "rasm-materials"
"""Folder and name the files of the packaged library share."""

# --- [TYPES] ----------------------------------------------------------------------------

type Plane = NDArray[numpy.float32]
type ControlValue = float | str | tuple[float, ...]

# --- [CONTROLS]


class Control(rasm.bindings.listing.Control, frozen=True, kw_only=True):
    """One value a stage reads, by its path, with its unit in the Unified Code for Units of Measure and a color in linear Rec.709."""

    kind: str = "number"
    offset: int = 0
    scalar: str = "float32"
    stride: int = 0

    @property
    def color(self) -> bool:
        """Whether its lanes hold a color."""
        return self.kind == "color"

    @property
    def named(self) -> bool:
        """Whether it holds a word in place of a number, or the name of an entry of a list."""
        return self.kind in {"entry", "word"}

    @property
    def entries(self) -> str:
        """Place of the list it names an entry of, in its record or one around it, blank for any other control."""
        return self.part or "" if self.kind == "entry" else ""

    @property
    def varies(self) -> bool:
        """Whether the control can follow a field, which a choice or a name cannot."""
        return not self.cases and not self.named

    @property
    def unstated(self) -> ControlValue:
        """What it holds where nothing states it: a blank name, or the number it starts from in every lane."""
        return "" if self.named else self.stated((self.start,) * self.lanes)

    def number(self, value: float, /) -> int | float:
        """Returns the shortest number the shader's scalar type stores as it stores `value`, so 1.1 for the nearest single."""
        stored = numpy.dtype(self.scalar).type(value)
        return float(numpy.format_float_positional(stored)) if stored.dtype.kind == "f" else int(stored)

    def stated(self, lanes: Iterable[float | None], /) -> ControlValue:
        """Returns lanes as a design states them, a lone one as it is and a choice by its name, `None` standing for a number without end."""
        numbers = tuple(self.number(math.inf if lane is None else lane) for lane in lanes)
        if self.lanes > 1:
            return numbers
        return next((case.name for case in self.cases if case.value == int(numbers[0])), numbers[0])


class SlotKind(StrEnum):
    """What a slot holds in place of a number."""

    PART = auto()
    PICTURE = auto()
    GUIDE = auto()
    ROWS = auto()
    RESPONSE = auto()
    FIELD = auto()
    SURFACE = auto()


class Slot(msgspec.Struct, frozen=True, kw_only=True):
    """Place in a record for what is no number: another record or a list of them, a picture, a prepared field, an answer to a field, or a field or an earlier surface by its name.

    `part` names the record that lies there or that its entries are, which `record` holds.
    """

    path: str
    kind: SlotKind
    part: str = ""
    title: str = ""
    meaning: str = ""
    record: "Part | None" = None


# --- [STAGES]


class Preset(msgspec.Struct, frozen=True):
    """One named setting of a record, or an entry of a list in one.

    - `values`: Controls by path, those at 0 left out and `None` for a number without end
    - `names`: Controls that hold a name, and the entries of arrays, by path
    - `rows`: Entries of each list of any length
    - `follows`: Controls that follow a field, as a design states them, each with its field in line
    - `bases`: Settings that the records inside it stand on
    - `source`: Where its values come from
    """

    name: str = ""
    values: Mapping[str, tuple[int | float | None, ...]] = msgspec.field(default_factory=dict)
    names: Mapping[str, str] = msgspec.field(default_factory=dict)
    rows: "Mapping[str, tuple[Preset, ...]]" = msgspec.field(default_factory=dict)
    follows: Mapping[str, Mapping[str, object]] = msgspec.field(default_factory=dict)
    source: str = ""
    bases: Mapping[str, str] = msgspec.field(default_factory=dict)
    title: str = ""
    family: str = ""
    synonyms: tuple[str, ...] = ()


class Described(msgspec.Struct, frozen=True, kw_only=True):
    """What a listing says of a record, with the words a person finds it by."""

    name: str
    size: int
    title: str = ""
    meaning: str = ""
    family: str = ""
    synonyms: tuple[str, ...] = ()


class Part(Described, frozen=True, kw_only=True, eq=False, dict=True):
    """A record that stages share, such as a bond or a joint, with settings of its own to put in a stage's record.

    - `controls`: Every number, color, choice and name, those of the records inside it included
    - `parts`, `slots`: Where records lie inside it, and what else holds no number
    """

    controls: tuple[Control, ...]
    parts: tuple[Slot, ...] = ()
    slots: tuple[Slot, ...] = ()
    _presets: tuple[Preset, ...] = ()
    _records: "Callable[[str], Part]"

    @cached_property
    def settings(self) -> tuple[Preset, ...]:
        """Its presets, each laid out by the entries and names of its lists."""
        return tuple(map(self.settled, self._presets))

    @cached_property
    def bases(self) -> Mapping[str, Preset]:
        """Settings by name."""
        return {preset.name: preset for preset in self.settings}

    @cached_property
    def _controls(self) -> Mapping[str, Control]:
        return {control.path: control for control in self.controls}

    def standard(self, preset: Preset | None = None, /) -> Mapping[str, ControlValue | None]:
        """Returns every control by path as one of its presets gives it, those of the entries it lists included, or as it starts without one. One that follows a field there is `None`."""
        held, controls = preset or Preset(), self._controls
        rows = ((f"{slot.path}[{index}]", slot.record, row) for slot in self.slots if slot.record is not None for index, row in enumerate(held.rows.get(slot.path, ())))
        return {
            **{
                path: None if path in held.follows else held.names[path] if path in held.names else control.stated(held.values[path]) if path in held.values else control.unstated
                for path, control in controls.items()
            },
            **{joined(place, path): value for place, record, row in rows for path, value in record.standard(row).items()},
        }

    def document(self, preset: Preset, /) -> dict[str, object]:
        """States a setting of the record as a design does: every control and what it follows, the entries of its lists, and what each record inside stands on."""

        def entries(held: Preset, path: str, /) -> Iterator[tuple[str, object]]:
            yield from ((joined(path, place), answer) for place, answer in held.follows.items())
            for place, rows in held.rows.items():
                for index, row in enumerate(rows):
                    entry = joined(path, f"{place}[{index}]")
                    yield from (((f"{entry}.name", row.name),) if row.name else ())
                    yield from entries(row, entry)

        bases = ((f"{path}.base", name) for path, name in preset.bases.items() if path)
        return nested_record((path_steps(path), value) for path, value in chain(entries(preset, ""), bases, self.standard(preset).items()) if value is not None)

    def settled(self, preset: Preset, around: tuple[tuple[Preset, str], ...] = (), /) -> Preset:
        """Lays the arrays of a setting out by entry, names what the number of an entry or a word stands for, and states the fields it follows, `around` the settings a row lies in with its place there."""
        arrays = {control.path.rpartition("[")[0]: control.lanes for control in self.controls if control.path.endswith("]")}
        values = dict(
            chain.from_iterable(
                ((f"{path}[{index}]", entry) for index, entry in enumerate(batched(held, arrays[path], strict=True))) if path in arrays else ((path, held),) for path, held in preset.values.items()
            )
        )

        def enclosing(path: str, /) -> tuple[tuple[Preset, str], ...]:
            steps = path.split(".")[:-1]
            return *((preset, ".".join(steps[:count])) for count in range(len(steps), -1, -1)), *around

        def called(control: Control, /) -> str:
            number, frames = int(values[control.path][0] or 0), enclosing(control.path)
            if not control.entries:
                return next((name for held, _ in frames for word, name in _words(held) if word == number), "")
            lists = (_entries(held, joined(place, control.entries)) for held, place in frames)
            return next((names[number - 1] for names in lists if 0 < number <= len(names)), "")

        def followed(path: str, answer: Mapping[str, object], /) -> Mapping[str, object]:
            """States what a control or a guide follows, a guide giving its numbers as they are."""
            control, knots = self._controls.get(path), msgspec.convert(answer.get("knots", ()), tuple[tuple[float, tuple[float | None, ...]], ...])
            points = {"knots": [[place, control.stated(lanes) if control is not None else lanes if len(lanes) > 1 else lanes[0]] for place, lanes in knots]} if knots else {}
            if "field" not in answer:
                return {**answer, **points}
            field = msgspec.convert(answer["field"], dict[str, object])
            stage = self._records(str(field["stage"]))
            return {**answer, **points, "field": stage.document(stage.settled(msgspec.convert(field, Preset)))}

        lists = {slot.path: slot.record for slot in self.slots if slot.record is not None}
        rows = {path: tuple(lists[path].settled(row, enclosing(path)) for row in held) for path, held in preset.rows.items()}
        return msgspec.structs.replace(
            preset,
            values={control.path: values[control.path] for control in self.controls if control.path in values and not control.named},
            names={**preset.names, **{control.path: name for control in self.controls if control.path in values and control.named and (name := called(control))}},
            rows=rows,
            follows={path: followed(path, answer) for path, answer in preset.follows.items()},
            bases={**preset.bases, **{joined(f"{path}[{index}]", place): base for path, held in rows.items() for index, row in enumerate(held) for place, base in row.bases.items()}},
        )


class Role(StrEnum):
    """What a stage does to a surface, or that it is a field controls follow."""

    SUBSTANCE = auto()
    FINISH = auto()
    WEAR = auto()
    JOIN = auto()
    FIELD = auto()


class Stage(Part, frozen=True, kw_only=True, eq=False, dict=True):
    """One process that forms or changes a surface, joins two, or gives a field.

    `surfaces` counts the surfaces it takes, or the earlier fields a field combines. `width` is the
    meters across which a picture shows it, and `lanes` the channels a field gives.
    """

    surfaces: int
    role: Role
    width: float
    lanes: int = 1

    @override
    def document(self, preset: Preset | str = "", /) -> dict[str, object]:
        """States the stage as a design does when it stands on a preset, by its name, or as zeros and blank names without one."""
        held, base = (self.bases.get(preset, Preset()), preset) if isinstance(preset, str) else (preset, preset.bases.get("", ""))
        return {"stage": self.name, **({"base": base} if base else {}), **super().document(held)}


# --- [PROPERTIES]


class Transform(StrEnum):
    """How a property answers when its surface is turned, mirrored, moved or raised."""

    NONE = auto()
    HEIGHT = auto()
    GRADIENT = auto()
    DIRECTION_UP = auto()
    DIRECTION_DOWN = auto()
    MOMENT = auto()
    AXIS = auto()
    POSITION = auto()
    IDENTITY = auto()


class Channel(msgspec.Struct, frozen=True, kw_only=True):
    """One property of a baked texel, its own `name` used in designs, named in files as `exchange` and in shading models as `inputs`, colors in linear Rec.709. A derived one follows from its `sources`."""

    name: str
    exchange: str
    inputs: tuple[str, ...]
    property: int
    lanes: int
    color: bool
    derived: bool
    transform: Transform
    sources: tuple[str, ...]
    code: str
    meaning: str
    least: float | None = None
    most: float | None = None
    unformed: tuple[float, ...]


class DeliveryRule(msgspec.Struct, frozen=True, kw_only=True):
    """What becomes of a property in a format, and why it is lost, everywhere or `when` a condition holds."""

    fidelity: Literal["kept", "approximated", "dropped"]
    when: str = ""
    reason: str | None = None


class DeliveryRules(msgspec.Struct, frozen=True, kw_only=True):
    """Rules of one format by the property they hold for, in the order they apply, and that of every other."""

    otherwise: DeliveryRule = DeliveryRule(fidelity="dropped")
    properties: Mapping[str, tuple[DeliveryRule, ...]] = MappingProxyType({})


class Shipped(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """What a listing states beside its records and properties.

    - `chains`: Stages of materials and histories the library ships by name, as a design states them
    - `profiles`: Files each tool or store writes for a material, with the property in every channel
    - `file_names`: Words that name a kind of picture, with the property in every channel
    - `packed_letters`: Property each letter of a packed file name stands for, `-` before one that is inverted
    - `deliveries`: What becomes of each property in a set of textures or another format, and why it is lost
    - `weights`: Properties of each layer by the lane that weighs it, those that count `always` where it shows and those that count once `changed`
    """

    chains: Mapping[str, object] = MappingProxyType({})
    profiles: Mapping[str, object] = MappingProxyType({})
    file_names: Mapping[str, object] = MappingProxyType({})
    packed_letters: Mapping[str, str] = MappingProxyType({})
    deliveries: Mapping[str, DeliveryRules] = MappingProxyType({})
    weights: Mapping[str, Mapping[Literal["always", "changed"], tuple[str, ...]]] = MappingProxyType({})
    interface: Interface = Interface(digest="", records=MappingProxyType({}), scalars=MappingProxyType({}), cases=MappingProxyType({}))


class Listing(Shipped, frozen=True, kw_only=True, eq=False, dict=True):
    """Everything a shader library offers: its records, those with a role among the stages, and the properties of a baked texel."""

    records: tuple[Part, ...] = ()
    properties: tuple[Channel, ...] = ()

    @classmethod
    def read(cls, paths: Iterable[Path], /) -> Outcome[Self]:
        """Decodes the listing of a shader library and those of libraries whose stages join it."""

        def merged(documents: tuple[_Document, ...], /) -> Outcome[Self]:
            if not documents:
                return Error(Fault.of(Reason.ABSENT, "shader library", member="listing"))
            records = {record.name: record for document in documents for record in document.records}
            channels = tuple(dict.fromkeys(document.channels for document in documents if document.channels))
            interface = next((document.interface for document in documents if document.interface.records), documents[0].interface)
            conflicts = tuple(record.name for document in documents for record in document.records if record != records[record.name])
            if conflicts or len(channels) > 1 or any(document.interface.records and document.interface != interface for document in documents):
                return Error(Fault.of(Reason.INVALID, "shader library", conflicts or "conflicting channel or interface definitions"))
            shipped = {name: dict(chain.from_iterable(getattr(document, name).items() for document in documents)) for name in Shipped.__struct_fields__ if name != "interface"}
            return Ok(cls(records=_parts(records), properties=next(iter(channels), ()), interface=interface, **shipped))

        decoder = msgspec.json.Decoder(_Document)
        return accumulated(RecordFile(path=path, decoder=decoder).read() for path in paths).bind(merged)

    @cached_property
    def stages(self) -> Mapping[str, Stage]:
        """Stages by their declared shader entry names."""
        return {part.name: part for part in self.records if isinstance(part, Stage)}

    @cached_property
    def parts(self) -> Mapping[str, Part]:
        """Every record a stage may hold by name, stages that lie in others included."""
        return {part.name: part for part in self.records}

    @cached_property
    def answers(self) -> Mapping[str, Control]:
        """Choices an answer to a field holds beside its points, as how it blends and where the field is read."""
        records, scalars, cases = self.interface.records, self.interface.scalars, self.interface.cases
        members = (member for name in ("field_response", "field_control") if name in records for member in records[name].members.values() if member.type.startswith("field_") and member.type in cases)
        return {member.name: Control(path=member.name, scalar=scalars[member.type], cases=tuple(Choice(name=name, value=value) for name, value in cases[member.type].items())) for member in members}

    @cached_property
    def channels(self) -> Mapping[str, Channel]:
        """Properties by the name files use."""
        return {channel.exchange: channel for channel in self.properties}

    @cached_property
    def exchanges(self) -> Mapping[str, str]:
        """Names files use of the properties, by those designs use."""
        return {channel.name: channel.exchange for channel in self.properties}

    @cached_property
    def subchannels(self) -> Mapping[str, tuple[str, "slice[int, int, None]"]]:
        """Properties stored as lanes of a wider property, by the offsets declared in the texel."""
        return {
            inner.exchange: (outer.exchange, slice(start, start + inner.lanes))
            for outer in self.properties
            if not outer.derived
            for inner in self.properties
            if not inner.derived and inner.lanes < outer.lanes
            if 0 <= (start := inner.property - outer.property) <= outer.lanes - inner.lanes
        }

    @cached_property
    def stored(self) -> Mapping[str, Channel]:
        """Independent properties of a texel, omitting derived values and duplicate lanes."""
        return {name: channel for name, channel in self.channels.items() if not channel.derived and name not in self.subchannels}

    @cached_property
    def sources(self) -> Mapping[str, tuple[str, ...]]:
        """Stored properties each derived one follows from, by the names files use."""
        return {name: tuple(self.exchanges[source] for source in channel.sources) for name, channel in self.channels.items() if channel.derived}

    @cached_property
    def layers(self) -> Mapping[str, tuple[str, int | None, bool]]:
        """Property and lane that weigh the layer each property belongs to, itself and no lane where none does, and whether it counts wherever that shows, by the names files use."""
        named, rows = self.exchanges, ((weight.partition("."), counts == "always", names) for weight, groups in self.weights.items() for counts, names in groups.items())
        weighed = {named[name]: (named[layer], int(lane or 0), always) for (layer, _, lane), always, names in rows for name in names if name in named}
        return {name: weighed.get(name, (name, None, False)) for name in self.channels}

    def channel(self, name: str, /) -> Outcome[Channel]:
        """Finds a property by the name files use, a fault telling that name where a design's own was given."""
        if name not in self.channels and (own := self.exchanges.get(name)) is not None:
            return Error(Fault.of(Reason.ABSENT, "listing", f"Files name it {own}", member=name))
        return named("listing", name, self.channels)

    def distinct(self, names: Collection[str], /) -> tuple[str, ...]:
        """Lists the properties among some that are no lanes of a wider one there."""
        return tuple(name for name in names if self.subchannels.get(name, ("",))[0] not in names)


# --- [DOCUMENTS]


class _Record(Described, frozen=True, kw_only=True):
    """A record as the listing states it, one with a role among the stages."""

    parameters: tuple[Control, ...] = ()
    presets: tuple[Preset, ...] = ()
    subject: str = ""
    role: Role | None = None
    surfaces: int = 0
    width: float = 0.0
    lanes: int = 1


class _Document(Shipped, frozen=True, kw_only=True):
    records: tuple[_Record, ...] = ()
    channels: tuple[Channel, ...] = ()


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [PATHS]


def path_steps(path: str, /) -> tuple[str | int, ...]:
    """Splits a path into the names and positions it passes."""
    return tuple(int(step[1:-1]) if step.startswith("[") else step for step in re.findall(r"[^.\[\]]+|\[\d+\]", path))


def nested_record(rows: Iterable[tuple[tuple[str | int, ...], object]], /) -> dict[str, object]:
    """Builds the record that holds each value at its path, a run of positions as a list."""

    def built(held: Iterable[tuple[tuple[str | int, ...], object]], /) -> object:
        within = {step: inner[0][1] if not inner[0][0] else built(inner) for step, inner in grouped((steps[0], (steps[1:], value)) for steps, value in held).items()}
        return [within[position] for position in sorted(step for step in within if isinstance(step, int))] or within

    return msgspec.convert(built(rows), dict[str, object])


def stated(document: object, path: str, /) -> object:
    """Reads what a document states at a path such as `formed[0].lots.red.share`, a name inside a list finding the entry that states it, `None` where it states nothing."""

    def entered(held: object, step: str | int, /) -> object:
        match held, step:
            case Mapping(), str():
                return held.get(step)
            case list(), int() if step < len(held):
                return held[step]
            case list(), str():
                return next((entry for entry in held if isinstance(entry, Mapping) and entry.get("name") == step), None)
            case _:
                return None

    return reduce(entered, path_steps(path), document)


def joined(path: str, name: str, /) -> str:
    """Returns the path of a member inside the record at another, either of them empty for the record itself."""
    return ".".join(filter(None, (path, name)))


# --- [PACKAGE]


@cache
def packaged_listing() -> Outcome[Listing]:
    """Reads the packaged listing without loading the shaders or their native library, for an editable install from the environment it stands in."""
    path = installed(SHIPPED.with_suffix(".json"))
    remedy = "Its install could not list the native declarations. `uv sync --reinstall-package rasm-textures --verbose` prints why"
    return Listing.read((path,)) if path.is_file() else Error(Fault.of(Reason.ABSENT, path.parent, remedy, member=path.name))


@cache
def packaged_words() -> Outcome[Shipped]:
    """Reads the words that name a texture file from the document of the library, which every install holds as it is written, so none has to be listed first."""
    return RecordFile(path=installed(SHIPPED.with_name("texture_sets.json")), decoder=msgspec.json.Decoder(Shipped)).read()


def listed(listing: Listing | None, /) -> Outcome[Listing]:
    """Returns the listing given, or the packaged one."""
    return packaged_listing() if listing is None else Ok(listing)


# --- [RECORDS]


def _parts(records: Mapping[str, _Record], /) -> tuple[Part, ...]:
    """Lays the members of every record out flat, each by its path and place, and joins the parts they are made of."""

    def walked(record: _Record, path: str, base: int, subject: str, /) -> Iterator[Control]:
        for member in record.parameters:
            about = member.subject or record.subject or subject
            for index in range(1 if member.count is None else member.count):
                place, offset = f"{path}{member.path}{'' if member.count is None else f'[{index}]'}", base + member.offset + index * member.stride
                yield msgspec.structs.replace(member, path=place, offset=offset, subject=about, count=None, supplied=member.supplied or (member.kind, member.path) == ("word", "name"))
                if member.kind == SlotKind.PART and member.part is not None:
                    yield from walked(records[member.part], f"{place}.", offset, about)

    @cache
    def part(name: str, /) -> Part:
        record = records[name]
        members = tuple(member for member in walked(record, "", 0, "") if not member.supplied)
        slots = tuple(
            Slot(path=held.path, kind=SlotKind(held.kind), part=held.part or "", title=held.title, meaning=held.meaning, record=part(held.part) if held.part in records else None)
            for held in members
            if held.kind in SlotKind
        )
        kind = Part if record.role is None else Stage
        return kind(
            **{field: getattr(record, field) for field in kind.__struct_fields__ if field in _Record.__struct_fields__},
            controls=tuple(member for member in members if member.kind not in SlotKind),
            parts=tuple(slot for slot in slots if slot.kind is SlotKind.PART),
            slots=tuple(slot for slot in slots if slot.kind is not SlotKind.PART),
            _presets=record.presets,
            _records=part,
        )

    return tuple(map(part, records))


def _entries(preset: Preset, place: str, /) -> tuple[str, ...]:
    """Names of the entries a setting lists at a place, in a list of any length or an array."""
    return tuple(row.name for row in preset.rows.get(place, ())) or tuple(takewhile(bool, (preset.names.get(f"{place}[{index}]", "") for index in count())))


def _words(preset: Preset, /) -> Iterator[tuple[int | float | None, str]]:
    """Numbers that stand for the names of the entries a setting lists, at any depth."""
    yield from ((number, name) for place, name in preset.names.items() for number in preset.values.get(f"{place}.name", ()))
    for row in chain.from_iterable(preset.rows.values()):
        yield from ((number, row.name) for number in row.values.get("name", ()))
        yield from _words(row)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "Channel",
    "Control",
    "ControlValue",
    "DeliveryRule",
    "DeliveryRules",
    "Listing",
    "Part",
    "Plane",
    "Preset",
    "Role",
    "Shipped",
    "SlotKind",
    "Stage",
    "Transform",
    "joined",
    "listed",
    "nested_record",
    "packaged_listing",
    "packaged_words",
    "path_steps",
    "stated",
]
