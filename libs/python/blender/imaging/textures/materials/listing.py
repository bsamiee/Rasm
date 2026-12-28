"""Stages, fields, controls and surface properties of a compiled material shader library, decoded from the listing beside it."""

from collections.abc import Iterable, Iterator, Mapping
from enum import auto, StrEnum
from functools import cache, cached_property
from itertools import batched, chain, count, takewhile
from pathlib import Path
import sys
from types import MappingProxyType
from typing import Final, Self

from expression import Error, Ok
import msgspec
import numpy
from numpy.typing import NDArray

import rasm.bindings.listing
from rasm.bindings.listing import Interface, named
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.files import RecordFile

# --- [VALUES] ---------------------------------------------------------------------------

SHIPPED: Final = Path(__file__).parent / "shaders" / "materials"
"""Folder and name the files of the packaged library share."""

# --- [TYPES] ----------------------------------------------------------------------------

type Plane = NDArray[numpy.float32]
type Value = float | str | tuple[float, ...]

# --- [CONTROLS]


class Control(rasm.bindings.listing.Control, frozen=True, kw_only=True):
    """One value a stage reads, by its path, with its unit in the Unified Code for Units of Measure and a color in linear Rec.709."""

    kind: str = "number"
    offset: int = 0
    scalar: str = "float32"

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

    def number(self, value: float, /) -> int | float:
        """Returns the shortest number the shader's scalar type stores as it stores `value`, so 1.1 for the nearest single."""
        stored = numpy.dtype(self.scalar).type(value)
        return float(numpy.format_float_positional(stored)) if stored.dtype.kind == "f" else int(stored)

    def stated(self, lanes: Iterable[float], /) -> Value:
        """Returns lanes as a design states them, a lone one as it is and a choice by its name."""
        numbers = tuple(map(self.number, lanes))
        names = {case.value: case.name for case in reversed(self.cases)}
        return numbers if self.lanes > 1 else names.get(int(numbers[0]), numbers[0]) if names else numbers[0]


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

    - `values`: Controls by path, those at 0 left out
    - `names`: Controls that hold a name, and the entries of arrays, by path
    - `rows`: Entries of each list of any length
    - `follows`: Controls that follow a field, as a design states them
    - `bases`: Settings that the records inside it stand on
    - `source`: Where its values come from
    """

    name: str = ""
    values: Mapping[str, tuple[int | float, ...]] = msgspec.field(default_factory=dict)
    names: Mapping[str, str] = msgspec.field(default_factory=dict)
    rows: "Mapping[str, tuple[Preset, ...]]" = msgspec.field(default_factory=dict)
    follows: Mapping[str, object] = msgspec.field(default_factory=dict)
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
    settings: tuple[Preset, ...] = ()

    @cached_property
    def bases(self) -> Mapping[str, Preset]:
        """Settings by name."""
        return {preset.name: preset for preset in self.settings}

    def standard(self, preset: Preset | None = None, /) -> Mapping[str, Value]:
        """Returns every control by path as one of its presets gives it, those of the entries it lists included, or at 0 without one. One that follows a field there is left out."""
        held = Preset() if preset is None else preset
        rows = ((f"{slot.path}[{index}]", slot.record, row) for slot in self.slots if slot.record is not None for index, row in enumerate(held.rows.get(slot.path, ())))
        return {
            **{
                control.path: held.names.get(control.path, "") if control.named else control.stated(held.values.get(control.path, (0,) * control.lanes))
                for control in self.controls
                if control.path not in held.follows
            },
            **{joined(place, path): value for place, record, row in rows for path, value in record.standard(row).items()},
        }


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
    meters across which a picture shows it, `lanes` the channels a field gives, and `neighbors`
    whether it reads more than its own point.
    """

    surfaces: int
    role: Role
    width: float
    lanes: int = 1
    neighbors: bool = False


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
    """One property of a baked texel, its own `name` used in designs, named in files as `exchange` and in shading models as `inputs`, colors in linear Rec.709."""

    name: str
    exchange: str
    inputs: tuple[str, ...]
    property: int
    lanes: int
    color: bool
    derived: bool
    transform: Transform
    code: str
    meaning: str
    least: float | None = None
    most: float | None = None
    unformed: tuple[float, ...]


class Shipped(msgspec.Struct, frozen=True, kw_only=True):
    """What a listing states beside its records and properties.

    - `chains`: Stages of materials and histories the library ships by name, as a design states them
    - `profiles`: Files each tool or store writes for a material, with the property in every channel
    - `file_names`: Words that name a kind of picture, with the property in every channel
    - `packed_letters`: Property each letter of a packed file name stands for, `-` before one that is inverted
    """

    chains: Mapping[str, object] = MappingProxyType({})
    profiles: Mapping[str, object] = MappingProxyType({})
    file_names: Mapping[str, object] = MappingProxyType({})
    packed_letters: Mapping[str, str] = MappingProxyType({})
    interface: Interface = Interface(digest="", records=MappingProxyType({}), scalars=MappingProxyType({}), cases=MappingProxyType({}))


class Listing(Shipped, frozen=True, kw_only=True, eq=False, dict=True):
    """Everything a shader library offers: its records, those with a role among the stages, and the properties of a baked texel."""

    records: tuple[Part, ...] = ()
    properties: tuple[Channel, ...] = ()

    @classmethod
    def read(cls, paths: Iterable[Path], /) -> Outcome[Self]:
        """Decodes the listing of a shader library and those of libraries whose stages join it."""

        def merged(documents: tuple[_Document, ...], /) -> Outcome[Self]:
            records = tuple(record for document in documents for record in document.records)
            listed = {record.name: record for record in records}
            channels = tuple(dict.fromkeys(document.channels for document in documents if document.channels))
            interfaces = tuple(document.interface for document in documents if document.interface.records)
            conflicts = tuple(record.name for record in records if record != listed[record.name])
            if not documents:
                return Error(Fault.of(Reason.ABSENT, "shader library", member="listing"))
            if conflicts or len(channels) > 1 or any(interface != interfaces[0] for interface in interfaces):
                return Error(Fault.of(Reason.INVALID, "shader library", conflicts or "conflicting channel or interface definitions"))
            shipped = {name: dict(chain.from_iterable(getattr(document, name).items() for document in documents)) for name in Shipped.__struct_fields__ if name != "interface"}
            return Ok(cls(records=_parts(listed), properties=next(iter(channels), ()), interface=next(iter(interfaces), documents[0].interface), **shipped))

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
    def channels(self) -> Mapping[str, Channel]:
        """Properties by the name files use."""
        return {channel.exchange: channel for channel in self.properties}

    def channel(self, name: str, /) -> Outcome[Channel]:
        """Finds a property by the name files use, a fault telling that name where a design's own was given."""
        own = next((channel.exchange for channel in self.properties if channel.name == name), None)
        held = named(self.channels, name, "listing")
        return held if own is None or held.is_ok() else Error(Fault.of(Reason.ABSENT, "listing", f"Files name it {own}", member=name))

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


# --- [DOCUMENTS]


class _Parameter(Control, frozen=True, kw_only=True):
    """A member of a record as the listing states it once, `count` entries `stride` bytes apart."""

    stride: int = 0


class _Record(Described, frozen=True, kw_only=True):
    """A record as the listing states it, one with a role among the stages."""

    parameters: tuple[_Parameter, ...] = ()
    presets: tuple[Preset, ...] = ()
    subject: str = ""
    role: Role | None = None
    surfaces: int = 0
    width: float = 0.0
    lanes: int = 1
    neighbors: bool = False


class _Document(Shipped, frozen=True, kw_only=True):
    records: tuple[_Record, ...] = ()
    channels: tuple[Channel, ...] = ()


# --- [OPERATIONS] -----------------------------------------------------------------------


def _parts(records: Mapping[str, _Record], /) -> tuple[Part, ...]:
    """Lays the members of every record out flat, each by its path and place, and joins the parts they are made of."""

    def walked(record: _Record, path: str, base: int, subject: str, /) -> Iterator[_Parameter]:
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
            if held.kind in set(SlotKind)
        )
        kind = Part if record.role is None else Stage
        made = kind(
            **{field: getattr(record, field) for field in kind.__struct_fields__ if field in _Record.__struct_fields__},
            controls=tuple(member for member in members if member.kind not in set(SlotKind)),
            parts=tuple(slot for slot in slots if slot.kind is SlotKind.PART),
            slots=tuple(slot for slot in slots if slot.kind is not SlotKind.PART),
        )
        return msgspec.structs.replace(made, settings=tuple(_settled(preset, made) for preset in record.presets))

    return tuple(map(part, records))


def _settled(preset: Preset, part: Part, around: tuple[tuple[Preset, str], ...] = (), /) -> Preset:
    """Lays the arrays of a setting out by entry, and names what the number of an entry or a word stands for, `around` the settings a row lies in with its place there."""
    arrays = {control.path.rpartition("[")[0]: control.lanes for control in part.controls if control.path.endswith("]")}
    values = dict(
        chain.from_iterable(
            ((f"{path}[{index}]", entry) for index, entry in enumerate(batched(held, arrays[path], strict=True))) if path in arrays else ((path, held),) for path, held in preset.values.items()
        )
    )

    def enclosing(path: str, /) -> tuple[tuple[Preset, str], ...]:
        steps = path.split(".")[:-1]
        return *((preset, ".".join(steps[:count])) for count in range(len(steps), -1, -1)), *around

    def called(control: Control, /) -> str:
        number, frames = int(values[control.path][0]), enclosing(control.path)
        if not control.entries:
            return next((name for held, _ in frames for word, name in _words(held) if word == number), "")
        lists = (_entries(held, joined(place, control.entries)) for held, place in frames)
        return next((names[number - 1] for names in lists if 0 < number <= len(names)), "")

    records = {slot.path: slot.record for slot in part.slots if slot.record is not None}
    rows = {path: tuple(_settled(row, records[path], enclosing(path)) for row in held) for path, held in preset.rows.items()}
    return msgspec.structs.replace(
        preset,
        values={control.path: values[control.path] for control in part.controls if control.path in values and not control.named},
        names={**preset.names, **{control.path: name for control in part.controls if control.path in values and control.named and (name := called(control))}},
        rows=rows,
        bases={**preset.bases, **{joined(f"{path}[{index}]", place): base for path, held in rows.items() for index, row in enumerate(held) for place, base in row.bases.items()}},
    )


def _entries(preset: Preset, place: str, /) -> tuple[str, ...]:
    """Names of the entries a setting lists at a place, in a list of any length or an array."""
    return tuple(row.name for row in preset.rows.get(place, ())) or tuple(takewhile(bool, (preset.names.get(f"{place}[{index}]", "") for index in count())))


def _words(preset: Preset, /) -> Iterator[tuple[int | float, str]]:
    """Numbers that stand for the names of the entries a setting lists, at any depth."""
    yield from ((number, name) for place, name in preset.names.items() for number in preset.values.get(f"{place}.name", ()))
    for row in chain.from_iterable(preset.rows.values()):
        yield from ((number, row.name) for number in row.values.get("name", ()))
        yield from _words(row)


def joined(path: str, name: str, /) -> str:
    """Returns the path of a member inside the record at another, either of them empty for the record itself."""
    return ".".join(filter(None, (path, name)))


@cache
def packaged_listing() -> Outcome[Listing]:
    """Reads the packaged listing without loading the shaders or their native library, for an editable install from the environment it stands in."""
    path = SHIPPED.with_suffix(".json")
    installed = Path(*__name__.split(".")[:-1], *path.parts[-2:])
    found = next(filter(Path.is_file, (path, *(Path(entry, installed) for entry in sys.path))), None)
    remedy = "Its install could not list the native declarations. `uv sync --reinstall-package rasm-textures --verbose` prints why"
    return Error(Fault.of(Reason.ABSENT, path.parent, remedy, member=path.name)) if found is None else Listing.read((found,))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Channel", "Control", "Listing", "Part", "Plane", "Preset", "Role", "SlotKind", "Stage", "Transform", "Value", "packaged_listing"]
