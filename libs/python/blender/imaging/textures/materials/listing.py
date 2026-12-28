"""Stages, controls and surface properties of a compiled material shader library, decoded from the listing beside it."""

from collections.abc import Callable, Iterable, Mapping
from enum import auto, IntEnum, StrEnum
from functools import cache, cached_property, partial, reduce
from itertools import chain, groupby
from keyword import iskeyword
from operator import getitem, or_
from pathlib import Path
import re
from types import GenericAlias, MappingProxyType
from typing import Annotated, Final, Self

from expression import Error, Ok
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.structs import Case

# --- [VALUES] ---------------------------------------------------------------------------

SHIPPED: Final = Path(__file__).parent / "shaders" / "materials.metallib"

# --- [TYPES] ----------------------------------------------------------------------------

type Plane = NDArray[numpy.float32]

# --- [FIELDS]


class FieldSpace(StrEnum):
    """Coordinate frame in which a material samples a variation field."""

    AUTOMATIC = auto()
    SITE = auto()
    STOCK = auto()
    RASTER = auto()


class Image[Source: str | Plane = str | Plane](Case, frozen=True, eq=False, tag=str.lower):
    """An image repeating every `scale` meters, or stretched once over the domain at 0.

    `lane` 0 to 3 reads that channel, 4 gives each lane of the control a channel of its own and 5
    reads the Rec.709 luminance. Supply a plane or the path to its file in a design.
    """

    image: Source
    lane: int = 0
    scale: float = 0.0
    offset: tuple[float, float, float] = (0.0, 0.0, 0.0)
    least: float = 0.0
    most: float = 1.0
    space: FieldSpace = FieldSpace.AUTOMATIC


class Noise(Case, frozen=True, tag=str.lower):
    """Fractal noise with features `scale` meters wide."""

    scale: float
    octaves: int = 4
    seed: int = 0
    offset: tuple[float, float, float] = (0.0, 0.0, 0.0)
    least: float = -1.0
    most: float = 1.0
    space: FieldSpace = FieldSpace.AUTOMATIC


class Property(Case, frozen=True, tag=str.lower):
    """One lane of a surface property as the material below left it, `property` its name in files."""

    property: str
    lane: int = 0
    least: float = 0.0
    most: float = 1.0


class IdentityField(Case, frozen=True, tag="identity"):
    """One stable draw per element, part, constituent, or region of the underlying surface."""

    property: str = "element"
    seed: int = 0


class Cavity(Case, frozen=True, tag=str.lower):
    """Share of the sky the finished relief hides within `radius` meters."""

    radius: float
    least: float = 0.0
    most: float = 1.0


class Curvature(Case, frozen=True, tag=str.lower):
    """Convexity in 1/m of the finished relief at the size of `radius` meters, the largest in lane 0 and the smallest in lane 1."""

    radius: float
    least: float
    most: float
    lane: int = 0


type Variation[Source: str | Plane = str | Plane] = Noise | Cavity | Curvature | Property | IdentityField | Image[Source]


class Varying[Source: str | Plane = str | Plane](msgspec.Struct, frozen=True):
    """A control that runs from `least` to `most` with its field, held in place of the control's value.

    `curve` bends the way between them by points of the field's share and the share the control takes
    there, two at one share making a step.
    """

    least: float | tuple[float, ...]
    most: float | tuple[float, ...]
    field: Variation[Source]
    curve: tuple[tuple[float, float], ...] = ()

    @property
    def kind(self) -> str:
        """Field tag shared by design documents and the native graph."""
        return str(self.field.__struct_config__.tag)

    def document(self, listing: "Listing", /) -> Mapping[str, object]:
        """States the control as a design does, an image by its path and a property by its own name."""
        stated = msgspec.structs.asdict(self.field)
        match self.field:
            case Image(image=numpy.ndarray()):
                raise ValueError("Use MaterialLibrary.design to save embedded image planes")
            case Property(property=name) | IdentityField(property=name):
                stated["property"] = found(listing.channels, name, "listing").name
            case _:
                pass
        law = {"kind": self.kind, **stated, **({"curve": self.curve} if self.curve else {})}
        return {"least": self.least, "most": self.most, "field": law}


# --- [STAGES]


class Choice(msgspec.Struct, frozen=True):
    """A control's exact document key and its native value, which other keys may share."""

    name: str
    value: int


class Control(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """One value a stage reads, with its unit in the Unified Code for Units of Measure, a color in linear Rec.709."""

    path: str
    offset: int
    scalar: str
    lanes: int
    code: str
    color: bool
    meaning: str = ""
    enumeration: str | None = None
    cases: tuple[Choice, ...] = ()
    least: float | None = None
    most: float | None = None
    usual_least: float | None = None
    usual_most: float | None = None

    def overlaps(self, start: int, stop: int, /) -> bool:
        """Whether the half-open byte range of a field intersects this control."""
        return self.offset < stop and start < self.offset + numpy.dtype(self.scalar).itemsize * self.lanes

    @cached_property
    def steps(self) -> tuple[str | int, ...]:
        """Field names and tuple indices leading to the control inside its record."""
        return tuple(int(step) if step.isdigit() else f"{step}_" if iskeyword(step) else step for step in re.findall(r"\w+", self.path))

    @property
    def annotation(self) -> object:
        """Type of the control: a named choice, or a bounded value or tuple of them, either of which a field may replace."""
        number = type(self.number(0))
        least, most = (None if bound is None else reach(0, self.number(bound)) for reach, bound in ((min, self.least), (max, self.most)))
        named = IntEnum(self.enumeration, [(case.name, case.value) for case in self.cases]) if self.enumeration is not None else getitem(Annotated, (number, msgspec.Meta(ge=least, le=most)))
        described = msgspec.Meta(description=self.meaning, extra={"unit": self.code, "color": self.color, "usual": (self.usual_least, self.usual_most)})
        return getitem(Annotated, (or_(named if self.lanes == 1 else GenericAlias(tuple, (named,) * self.lanes), Varying[str]), described))

    def number(self, value: float, /) -> int | float:
        """Returns the shortest number the shader's scalar type stores as it stores `value`, so 1.1 for the nearest single."""
        stored = numpy.dtype(self.scalar).type(value)
        return (float if stored.dtype.kind == "f" else int)(str(stored))

    @cached_property
    def initial(self) -> tuple[int, ...]:
        """The zero-filled lanes, using the first listed choice when zero has no name."""
        return (self.cases[0].value if self.cases and all(case.value for case in self.cases) else 0,) * self.lanes

    def stated(self, lanes: tuple[float, ...], /) -> object:
        """Returns the control's value over its lanes, a lone one as it is."""
        return tuple(map(self.number, lanes)) if self.lanes > 1 else self.number(lanes[0])

    def held(self, record: msgspec.Struct, /) -> object:
        """Returns the value or `Varying` a record of the stage holds for the control."""

        def entered(within: object, step: str | int, /) -> object:
            return within[step] if isinstance(within, tuple) and isinstance(step, int) else getattr(within, str(step))

        return reduce(entered, self.steps, record)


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

    @cached_property
    def layout(self) -> numpy.dtype[numpy.void]:
        """Place of every control by path in the record compiled shaders read."""
        return numpy.dtype({
            "names": [control.path for control in self.controls],
            "formats": [(control.scalar, (control.lanes,)) for control in self.controls],
            "offsets": [control.offset for control in self.controls],
            "itemsize": self.size,
        })

    @cached_property
    def bases(self) -> Mapping[str, Preset]:
        """Settings by name."""
        return {preset.name: preset for preset in self.settings}

    @cached_property
    def record(self) -> type[msgspec.Struct]:
        """Frozen record of the controls, nested as the shader nests them, each field typed with its limits, unit and meaning.

        The library refuses a 0 below a control's lower limit, so records start from a preset where one exists.
        """

        def nested(name: str, fields: Mapping[str | int, tuple[object, object]], /) -> type[msgspec.Struct]:
            return msgspec.defstruct(name, [(str(field), *held) for field, held in fields.items()], frozen=True, kw_only=True, forbid_unknown_fields=True, module=__name__)

        def typed(name: str, fields: Mapping[str | int, tuple[object, object]], /) -> tuple[object, object]:
            if 0 in fields:
                kinds, zeros = zip(*fields.values(), strict=True)
                return GenericAlias(tuple, kinds), zeros
            made = nested(name, fields)
            return made, made()

        return nested(self.name, _folded(((control.steps, (control.annotation, control.stated(control.initial))) for control in self.controls), typed))

    def preset(self, name: str | None = None, /, **changes: object) -> msgspec.Struct:
        """Returns a record holding a listed setting, the first one unless named, with changes to its fields.

        A mapping changes fields inside a nested record, and text names a choice. A name the part does
        not hold raises `LookupError` with those it does.
        """
        base = next(iter(self.settings), None) if name is None else found(self.bases, name, self.name)
        values = base.values if base is not None else {}

        def joined(_: str, fields: Mapping[str | int, object], /) -> object:
            return tuple(fields.values()) if 0 in fields else fields

        stated = ((control.steps, control.stated(values.get(control.path, control.initial))) for control in self.controls)
        return _changed(msgspec.convert(_folded(stated, joined), self.record), changes)


class Role(StrEnum):
    """What a stage does to a surface."""

    SUBSTANCE = auto()
    FINISH = auto()
    WEAR = auto()
    JOIN = auto()


class Stage(Part, frozen=True, kw_only=True, eq=False, dict=True):
    """One process that forms or changes a surface, or joins two, and the meters across which a picture shows it."""

    surfaces: int
    role: Role
    width: float


# --- [PROPERTIES]


class Channel(msgspec.Struct, frozen=True, kw_only=True):
    """One property of a baked texel, its own `name` used in designs, named in files as `exchange` and in shading models as `inputs`, colors in linear Rec.709."""

    name: str
    exchange: str
    inputs: tuple[str, ...]
    property: int
    lanes: int
    color: bool
    derived: bool
    code: str
    meaning: str
    least: float | None = None
    most: float | None = None
    unformed: tuple[float, ...]


# --- [INTERFACE]


class NativeType(msgspec.Struct, frozen=True):
    """C type and the number of pointer indirections over it."""

    type: str
    pointer: int


class Parameter(NativeType, frozen=True):
    """One named argument of a native operation."""

    name: str


class Field(Parameter, frozen=True, tag="field", tag_field="kind"):
    """Storage of a single value or an array in a native record."""

    offset: int
    count: int


class Function(msgspec.Struct, frozen=True, tag="function", tag_field="kind"):
    """One function pointer in the native interface, with arguments in declaration order."""

    name: str
    offset: int
    result: NativeType
    parameters: tuple[Parameter, ...]


class Record(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Native record layout, absent for an opaque type."""

    size: int | None = None
    alignment: int | None = None
    fields: tuple[Field | Function, ...] = ()

    @cached_property
    def members(self) -> Mapping[str, Field]:
        """Data fields by their names in the native declaration."""
        return {field.name: field for field in self.fields if isinstance(field, Field)}


class Interface(msgspec.Struct, frozen=True, kw_only=True):
    """Declarations and measured representations of the native library the shaders were listed with."""

    digest: str
    records: Mapping[str, Record]
    scalars: Mapping[str, str]
    cases: Mapping[str, Mapping[str, int]]


class Listing(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Everything a shader library offers."""

    formations: tuple[Stage, ...] = msgspec.field(name="stages")
    components: tuple[Part, ...] = msgspec.field(name="parts")
    properties: tuple[Channel, ...] = msgspec.field(name="channels")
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
            return Ok(cls(formations=stages, components=components, properties=properties, interface=interface))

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


def found[T](held: Mapping[str, T], name: str, subject: str, /) -> T:
    """Reads an entry by name.

    Returns:
        The entry held under the name.

    Raises:
        LookupError: Unknown name, with those the subject holds.
    """
    if name not in held:
        raise LookupError(f"{subject} holds no {name}, but {', '.join(held)}")
    return held[name]


def _changed(record: msgspec.Struct, changes: Mapping[str, object], /) -> msgspec.Struct:
    held = msgspec.structs.asdict(record)

    def changed(name: str, change: object, /) -> object:
        match found(held, name, type(record).__name__), change:
            case msgspec.Struct() as nested, Mapping():
                return _changed(nested, {str(field): value for field, value in change.items()})
            case IntEnum() as choice, str():
                return found(type(choice).__members__, change, name)
            case _:
                return change

    return msgspec.structs.replace(record, **{name: changed(name, change) for name, change in changes.items()})


def _folded[T](rows: Iterable[tuple[tuple[str | int, ...], T]], join: Callable[[str, Mapping[str | int, T]], T], name: str = "", /) -> Mapping[str | int, T]:
    """Groups rows by the first step of their paths, joining what lies deeper into one value, innermost first."""
    groups = {step: tuple((steps[1:], leaf) for steps, leaf in held) for step, held in groupby(rows, key=lambda row: row[0][0])}
    return {step: join(within, _folded(held, join, within)) if held[0][0] else held[0][1] for step, held in groups.items() for within in (step if isinstance(step, str) else name,)}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "SHIPPED",
    "Cavity",
    "Channel",
    "Choice",
    "Control",
    "Curvature",
    "Field",
    "FieldSpace",
    "Function",
    "IdentityField",
    "Image",
    "Interface",
    "Listing",
    "Member",
    "NativeType",
    "Noise",
    "Parameter",
    "Part",
    "Plane",
    "Preset",
    "Property",
    "Record",
    "Role",
    "Stage",
    "Variation",
    "Varying",
    "packaged_listing",
]
