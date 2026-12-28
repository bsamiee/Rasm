"""Stages, fields, controls and surface properties of a compiled material shader library, decoded from the listing beside it."""

from collections.abc import Iterable, Mapping
from difflib import get_close_matches
from enum import auto, StrEnum
from functools import cache, cached_property, partial
from itertools import chain
from pathlib import Path
import sys
from types import MappingProxyType
from typing import Final, Self

from expression import Error, Ok
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.textures.materials.interface import Interface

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
    """One value a stage reads, with its unit in the Unified Code for Units of Measure, a color in linear Rec.709."""

    path: str
    offset: int
    scalar: str
    lanes: int
    code: str
    color: bool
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
        """Whether the control can follow a field, which a named choice cannot."""
        return not self.cases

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


class Slot(msgspec.Struct, frozen=True, kw_only=True):
    """Place in a record for a picture, a prepared field, an answer to a field or a list of any length, `part` naming the record of its entries."""

    path: str
    kind: SlotKind
    part: str = ""
    meaning: str = ""


# --- [STAGES]


class Preset(msgspec.Struct, frozen=True):
    """Controls of one named setting by path, those at 0 left out, `names` for repeated parts by theirs and the `source` of its values."""

    name: str
    values: Mapping[str, tuple[int | float, ...]]
    names: Mapping[str, str] = msgspec.field(default_factory=dict)
    source: str = ""


class Member(msgspec.Struct, frozen=True):
    """Path inside a record where another part lies, `part` naming it in the listing."""

    path: str
    part: str


class Part(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """A record that stages share, such as a bond or a joint, with settings of its own to put in a stage's record."""

    name: str
    size: int
    parts: tuple[Member, ...]
    controls: tuple[Control, ...] = msgspec.field(name="parameters")
    settings: tuple[Preset, ...] = msgspec.field(name="presets")
    slots: tuple[Slot, ...] = ()

    @cached_property
    def bases(self) -> Mapping[str, Preset]:
        """Settings by name."""
        return {preset.name: preset for preset in self.settings}

    def standard(self, preset: Preset | None = None, /) -> Mapping[str, Value]:
        """Returns every control by path as one of its presets gives it, or at 0 without one."""
        values = {} if preset is None else preset.values
        return {control.path: control.stated(values.get(control.path, (0,) * control.lanes)) for control in self.controls}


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
    """Everything a shader library offers, `chains` the stages of materials and histories it ships by name, as a design states them."""

    formations: tuple[Stage, ...] = msgspec.field(default=(), name="stages")
    components: tuple[Part, ...] = msgspec.field(default=(), name="parts")
    properties: tuple[Channel, ...] = msgspec.field(default=(), name="channels")
    chains: Mapping[str, object] = MappingProxyType({})
    interface: Interface = Interface(digest="", records=MappingProxyType({}), scalars=MappingProxyType({}), cases=MappingProxyType({}))

    @classmethod
    def read(cls, paths: Iterable[Path], /) -> Outcome[Self]:
        """Decodes the listing of a shader library and those of libraries whose stages join it."""

        def merged(listings: tuple[Self, ...], /) -> Outcome[Self]:
            if not listings:
                return Error(Fault.of(Reason.ABSENT, "shader library", member="listing"))
            parts = tuple(part for listing in listings for part in chain(listing.components, listing.formations))
            records = {part.name: part for part in parts}
            properties = next((listing.properties for listing in listings if listing.properties), ())
            interface = next((listing.interface for listing in listings if listing.interface.records), listings[0].interface)
            conflicts = tuple(part.name for part in parts if part is not (held := records[part.name]) and msgspec.structs.astuple(part) != msgspec.structs.astuple(held))
            if conflicts or any((listing.properties and listing.properties != properties) or (listing.interface.records and listing.interface != interface) for listing in listings):
                return Error(Fault.of(Reason.INVALID, "shader library", conflicts or "conflicting channel or interface definitions"))
            stages = tuple(part for part in records.values() if isinstance(part, Stage))
            components = tuple(part for part in records.values() if not isinstance(part, Stage))
            chains = {name: held for listing in listings for name, held in listing.chains.items()}
            return Ok(cls(formations=stages, components=components, properties=properties, chains=chains, interface=interface))

        def decoded(path: Path, /) -> Outcome[Self]:
            return catch(Path.read_bytes, exception=OSError)(path).bind(catch(msgspec.json.Decoder(cls).decode, exception=msgspec.DecodeError)).map_error(partial(Fault.of, Reason.UNREADABLE, path))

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


# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def packaged_listing() -> Outcome[Listing]:
    """Reads the packaged listing without loading the shaders or their native library."""
    path = SHIPPED.with_suffix(".json")
    return Listing.read((path,)) if path.is_file() else Error(Fault.of(Reason.ABSENT, path, member="material listing"))


def shipped_library(name: str, /) -> Path:
    """Returns where this package holds a native library, under the file name of this platform."""
    return SHIPPED.with_name({"darwin": f"lib{name}.dylib", "win32": f"{name}.dll"}.get(sys.platform, f"lib{name}.so"))


def named[T](held: Mapping[str, T], name: str, subject: object, /) -> Outcome[T]:
    """Reads an entry by name.

    Returns:
        The entry, or a fault listing the names the subject holds, the nearest of them where they are many.
    """
    if name in held:
        return Ok(held[name])
    near = get_close_matches(name, held, n=5, cutoff=0.0)
    return Error(Fault.of(Reason.ABSENT, subject, f"Nearest: {', '.join(near)}" if len(held) > 2 * len(near) else f"Fits: {', '.join(held)}", member=name))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Channel", "Choice", "Control", "Listing", "Member", "Part", "Plane", "Preset", "Role", "Slot", "SlotKind", "Stage", "Transform", "Value", "named", "packaged_listing"]
