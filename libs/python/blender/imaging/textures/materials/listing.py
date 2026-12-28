"""Stages, fields, controls and surface properties of a compiled material shader library, decoded from the listing beside it."""

from collections.abc import Iterable, Iterator, Mapping
from enum import auto, StrEnum
from functools import cache, cached_property, partial
from itertools import batched, chain, count, takewhile
from pathlib import Path
import sys
from types import MappingProxyType
from typing import Final, Self

from expression import Error, Ok
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.bindings.library import library_file
from rasm.bindings.listing import Interface, named
from rasm.records.faults import accumulated, Fault, Outcome, Reason

# --- [VALUES] ---------------------------------------------------------------------------

SHIPPED: Final = Path(__file__).parent / "shaders" / "materials.metallib"

# --- [TYPES] ----------------------------------------------------------------------------

type Plane = NDArray[numpy.float32]
type Value = float | str | tuple[float, ...]

# --- [CONTROLS]


class Choice(msgspec.Struct, frozen=True):
    """A control's exact document key and its native value, which other keys may share."""

    name: str
    value: int


class Control(msgspec.Struct, frozen=True, kw_only=True):
    """One value a stage reads, with its unit in the Unified Code for Units of Measure, a color in linear Rec.709.

    A `named` one holds a word in place of a number, or the name of an entry of the list `entries` places
    in its record or one around it.
    """

    path: str
    offset: int
    scalar: str
    lanes: int
    code: str
    color: bool
    named: bool = False
    entries: str = ""
    title: str = ""
    meaning: str = ""
    subject: str = ""
    enumeration: str | None = None
    cases: tuple[Choice, ...] = ()
    least: float | None = None
    most: float | None = None
    usual_least: float | None = None
    usual_most: float | None = None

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

    PICTURE = auto()
    GUIDE = auto()
    ROWS = auto()
    RESPONSE = auto()
    FIELD = auto()
    SURFACE = auto()


class Slot(msgspec.Struct, frozen=True, kw_only=True):
    """Place in a record for what is no number: a picture, a prepared field, an answer to a field, a list of any length, or a field or an earlier surface by its name.

    `part` names the record of its entries, which `record` holds.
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


class Member(msgspec.Struct, frozen=True):
    """Path inside a record where another part lies, `part` naming it in the listing and `record` that part."""

    path: str
    part: str
    record: "Part | None" = None


class Part(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """A record that stages share, such as a bond or a joint, with settings of its own to put in a stage's record."""

    name: str
    size: int
    parts: tuple[Member, ...]
    controls: tuple[Control, ...]
    settings: tuple[Preset, ...]
    slots: tuple[Slot, ...] = ()
    title: str = ""
    meaning: str = ""
    family: str = ""
    synonyms: tuple[str, ...] = ()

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


class Listing(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Everything a shader library offers.

    - `chains`: Stages of materials and histories it ships by name, as a design states them
    - `profiles`: Files each tool or store writes for a material, with the property in every channel
    - `file_names`: Words that name a kind of picture, with the property in every channel
    - `packed_letters`: Property each letter of a packed file name stands for, `-` before one that is inverted
    """

    formations: tuple[Stage, ...] = ()
    components: tuple[Part, ...] = ()
    properties: tuple[Channel, ...] = ()
    chains: Mapping[str, object] = MappingProxyType({})
    profiles: Mapping[str, object] = MappingProxyType({})
    file_names: Mapping[str, object] = MappingProxyType({})
    packed_letters: Mapping[str, str] = MappingProxyType({})
    interface: Interface = Interface(digest="", records=MappingProxyType({}), scalars=MappingProxyType({}), cases=MappingProxyType({}))

    @classmethod
    def read(cls, paths: Iterable[Path], /) -> Outcome[Self]:
        """Decodes the listing of a shader library and those of libraries whose stages join it."""

        def merged(documents: tuple[_Document, ...], /) -> Outcome[Self]:
            if not documents:
                return Error(Fault.of(Reason.ABSENT, "shader library", member="listing"))
            records = tuple(record for document in documents for record in document.records)
            listed = {record.name: record for record in records}
            channels = next((document.channels for document in documents if document.channels), ())
            interface = next((document.interface for document in documents if document.interface.records), documents[0].interface)
            conflicts = tuple(record.name for record in records if record != listed[record.name])
            if conflicts or any((document.channels and document.channels != channels) or (document.interface.records and document.interface != interface) for document in documents):
                return Error(Fault.of(Reason.INVALID, "shader library", conflicts or "conflicting channel or interface definitions"))
            parts = _parts(listed)
            return Ok(
                cls(
                    formations=tuple(part for part in parts if isinstance(part, Stage)),
                    components=tuple(part for part in parts if not isinstance(part, Stage)),
                    properties=channels,
                    chains=dict(chain.from_iterable(document.chains.items() for document in documents)),
                    profiles=dict(chain.from_iterable(document.profiles.items() for document in documents)),
                    file_names=dict(chain.from_iterable(document.file_names.items() for document in documents)),
                    packed_letters=dict(chain.from_iterable(document.packed_letters.items() for document in documents)),
                    interface=interface,
                )
            )

        def decoded(path: Path, /) -> Outcome[_Document]:
            read = catch(Path.read_bytes, exception=OSError)(path)
            return read.bind(catch(msgspec.json.Decoder(_Document).decode, exception=msgspec.DecodeError)).map_error(partial(Fault.of, Reason.UNREADABLE, path))

        return accumulated(map(decoded, paths)).bind(merged)

    @cached_property
    def stages(self) -> Mapping[str, Stage]:
        """Stages by their declared shader entry names."""
        return {stage.name: stage for stage in self.formations}

    @cached_property
    def parts(self) -> Mapping[str, Part]:
        """Every record a stage may hold by name, stages that lie in others included."""
        return {part.name: part for part in chain(self.components, self.formations)}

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


class _Parameter(msgspec.Struct, frozen=True, kw_only=True):
    """A member of a record as the listing states it once, `count` entries `stride` bytes apart."""

    path: str
    kind: str
    offset: int
    count: int | None = None
    stride: int = 0
    part: str = ""
    scalar: str = "float32"
    lanes: int = 1
    code: str = "1"
    least: float | None = None
    most: float | None = None
    usual_least: float | None = None
    usual_most: float | None = None
    enumeration: str | None = None
    cases: tuple[Choice, ...] = ()
    supplied: bool = False
    title: str = ""
    meaning: str = ""
    subject: str = ""


class _Record(msgspec.Struct, frozen=True, kw_only=True):
    """A record as the listing states it, one with a role among the stages."""

    name: str
    size: int
    parameters: tuple[_Parameter, ...] = ()
    presets: tuple[Preset, ...] = ()
    role: Role | None = None
    surfaces: int = 0
    width: float = 0.0
    lanes: int = 1
    neighbors: bool = False
    title: str = ""
    meaning: str = ""
    subject: str = ""
    family: str = ""
    synonyms: tuple[str, ...] = ()


class _Document(msgspec.Struct, frozen=True, kw_only=True):
    records: tuple[_Record, ...] = ()
    channels: tuple[Channel, ...] = ()
    chains: Mapping[str, object] = MappingProxyType({})
    profiles: Mapping[str, object] = MappingProxyType({})
    file_names: Mapping[str, object] = MappingProxyType({})
    packed_letters: Mapping[str, str] = MappingProxyType({})
    interface: Interface = Interface(digest="", records=MappingProxyType({}), scalars=MappingProxyType({}), cases=MappingProxyType({}))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _parts(records: Mapping[str, _Record], /) -> tuple[Part, ...]:
    """Lays the members of every record out flat, each by its path and place, and joins the parts they are made of."""

    def walked(record: _Record, path: str, base: int, subject: str, /) -> Iterator[tuple[str, int, str, _Parameter]]:
        for member in record.parameters:
            about = member.subject or record.subject or subject
            for index in range(1 if member.count is None else member.count):
                place, offset = f"{path}{member.path}{'' if member.count is None else f'[{index}]'}", base + member.offset + index * member.stride
                yield place, offset, about, member
                if member.kind == "part":
                    yield from walked(records[member.part], f"{place}.", offset, about)

    def control(place: str, offset: int, subject: str, member: _Parameter, /) -> Control:
        return Control(
            path=place,
            offset=offset,
            subject=subject,
            color=member.kind == "color",
            named=member.kind in {"entry", "word"},
            entries=member.part if member.kind == "entry" else "",
            **{name: getattr(member, name) for name in ("scalar", "lanes", "code", "title", "meaning", "enumeration", "cases", "least", "most", "usual_least", "usual_most")},
        )

    @cache
    def part(name: str, /) -> Part:
        record = records[name]
        rows = tuple(walked(record, "", 0, ""))
        slots = tuple(
            Slot(path=place, kind=SlotKind(member.kind), part=member.part, title=member.title, meaning=member.meaning, record=part(member.part) if member.part in records else None)
            for place, _, _, member in rows
            if member.kind in set(SlotKind) and not member.supplied
        )
        made = Part(
            name=name,
            size=record.size,
            parts=tuple(Member(place, member.part, part(member.part)) for place, _, _, member in rows if member.kind == "part"),
            controls=tuple(control(*row) for row in rows if row[-1].kind not in {"part", *SlotKind} and not row[-1].supplied and (row[-1].kind, row[-1].path) != ("word", "name")),
            settings=(),
            slots=slots,
            title=record.title,
            meaning=record.meaning,
            family=record.family,
            synonyms=record.synonyms,
        )
        made = msgspec.structs.replace(made, settings=tuple(_settled(preset, made) for preset in record.presets))
        if record.role is None:
            return made
        held = {field: getattr(made, field) for field in made.__struct_fields__}
        return Stage(**held, surfaces=record.surfaces, role=record.role, width=record.width, lanes=record.lanes, neighbors=record.neighbors)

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
    return Error(Fault.of(Reason.ABSENT, path.parent, "It is written where the package is installed, with clang and jq on PATH", member=path.name)) if found is None else Listing.read((found,))


def shipped_library(name: str, /) -> Path:
    """Returns where this package holds a native library, under the file name of this platform."""
    return library_file(SHIPPED.parent, name)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Channel", "Choice", "Control", "Listing", "Member", "Part", "Plane", "Preset", "Role", "Slot", "SlotKind", "Stage", "Transform", "Value", "packaged_listing", "shipped_library"]
