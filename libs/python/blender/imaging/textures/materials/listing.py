"""Stages, controls and surface properties of a compiled material shader library, decoded from the listing beside it."""

from collections.abc import Callable, Iterable, Mapping
from enum import IntEnum
from functools import cached_property, partial, reduce
from itertools import chain, groupby
from keyword import iskeyword
from operator import getitem, or_
from pathlib import Path
import re
from types import GenericAlias
from typing import Annotated, Self

from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.fields import Case, words

# --- [TYPES] ----------------------------------------------------------------------------

type Plane = NDArray[numpy.float32]

# --- [FIELDS]


class Image(Case, frozen=True, eq=False):
    """An image repeating every `scale` meters, or stretched once over the domain at 0.

    `lane` 0 to 3 reads that channel, 4 gives each lane of the control a channel of its own and 5
    reads the Rec.709 luminance.
    """

    image: Plane
    lane: int = 0
    scale: float = 0.0
    offset: tuple[float, float, float] = (0.0, 0.0, 0.0)
    least: float = 0.0
    most: float = 1.0


class Noise(Case, frozen=True):
    """Fractal noise with features `scale` meters wide."""

    scale: float
    octaves: int = 4
    seed: int = 0
    offset: tuple[float, float, float] = (0.0, 0.0, 0.0)
    least: float = -1.0
    most: float = 1.0


class Property(Case, frozen=True):
    """One lane of the surface property numbered `property`, as the material below left it."""

    property: int
    lane: int = 0
    least: float = 0.0
    most: float = 1.0


class Cavity(Case, frozen=True):
    """Share of the sky the finished relief hides within `radius` meters."""

    radius: float
    least: float = 0.0
    most: float = 1.0


class Curvature(Case, frozen=True):
    """Convexity in 1/m of the finished relief at the size of `radius` meters, the largest in lane 0 and the smallest in lane 1."""

    radius: float
    least: float
    most: float
    lane: int = 0


class Varying(msgspec.Struct, frozen=True):
    """A control that runs from `least` to `most` with its field, held in place of the control's value."""

    least: float | tuple[float, ...]
    most: float | tuple[float, ...]
    field: Image | Noise | Property | Cavity | Curvature


# --- [STAGES]


class Choice(msgspec.Struct, frozen=True):
    """One named value of a control."""

    name: str
    value: int


class Control(msgspec.Struct, frozen=True, kw_only=True):
    """One value a stage reads, with its unit in the Unified Code for Units of Measure, a color in linear Rec.709."""

    path: str
    scalar: str
    lanes: int
    code: str
    color: bool
    meaning: str = ""
    cases: tuple[Choice, ...] = ()
    least: float | None = None
    most: float | None = None
    usual_least: float | None = None
    usual_most: float | None = None

    @property
    def steps(self) -> tuple[str | int, ...]:
        """Field names and tuple indices leading to the control inside its record."""
        return tuple(int(step) if step.isdigit() else f"{step}_" if iskeyword(step) else step for step in re.findall(r"\w+", self.path))

    @property
    def annotation(self) -> object:
        """Type of the control: a named choice, or a bounded value or tuple of them, either of which a field may replace."""
        number = type(self.number(0))
        least, most = (None if bound is None else reach(0, self.number(bound)) for reach, bound in ((min, self.least), (max, self.most)))
        named = (
            IntEnum("".join(map(str.capitalize, words(self.path))), [(case.name, case.value) for case in self.cases]) if self.cases else getitem(Annotated, (number, msgspec.Meta(ge=least, le=most)))
        )
        described = msgspec.Meta(description=self.meaning, extra={"unit": self.code, "color": self.color, "usual": (self.usual_least, self.usual_most)})
        return getitem(Annotated, (or_(named if self.lanes == 1 else GenericAlias(tuple, (named,) * self.lanes), Varying), described))

    def number(self, value: float, /) -> float:
        """Returns the shortest number the shader's scalar type stores as it stores `value`, so 1.1 for the nearest single."""
        stored = numpy.dtype(self.scalar).type(value)
        return (float if stored.dtype.kind == "f" else int)(str(stored))

    def stated(self, lanes: tuple[float, ...], /) -> object:
        """Returns the control's value over its lanes, a lone one as it is."""
        return tuple(map(self.number, lanes)) if self.lanes > 1 else self.number(lanes[0])

    def held(self, record: msgspec.Struct, /) -> object:
        """Returns the value or `Varying` a record of the stage holds for the control."""

        def entered(within: object, step: str | int, /) -> object:
            return within[step] if isinstance(within, tuple) and isinstance(step, int) else getattr(within, str(step))

        return reduce(entered, self.steps, record)


class Preset(msgspec.Struct, frozen=True):
    """Controls of one named setting by path, those at 0 left out."""

    name: str
    values: Mapping[str, tuple[int | float, ...]]


class Member(msgspec.Struct, frozen=True):
    """Path inside a record where another part lies, `part` naming it in the listing."""

    path: str
    part: str


class Part(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """A record that stages share, such as a bond or a joint, with settings of its own to put in a stage's record."""

    name: str
    parts: tuple[Member, ...]
    controls: tuple[Control, ...] = msgspec.field(name="parameters")
    settings: tuple[Preset, ...] = msgspec.field(name="presets")

    @cached_property
    def record(self) -> type[msgspec.Struct]:
        """Frozen record of the controls, nested as the shader nests them, each field typed with its limits, unit and meaning and 0 where left out.

        The library refuses a 0 below a control's lower limit, so records start from a preset where one exists.
        """

        def nested(name: str, fields: Mapping[str | int, tuple[object, object]], /) -> type[msgspec.Struct]:
            title = "".join(map(str.capitalize, words(name)))
            return msgspec.defstruct(title, [(str(field), *held) for field, held in fields.items()], frozen=True, kw_only=True, forbid_unknown_fields=True, module=__name__)

        def typed(name: str, fields: Mapping[str | int, tuple[object, object]], /) -> tuple[object, object]:
            if 0 in fields:
                kinds, zeros = zip(*fields.values(), strict=True)
                return GenericAlias(tuple, kinds), zeros
            made = nested(name, fields)
            return made, made()

        return nested(self.name, _folded(((control.steps, (control.annotation, control.stated((0,) * control.lanes))) for control in self.controls), typed))

    @cached_property
    def presets(self) -> Mapping[str, msgspec.Struct]:
        """Records of the listed settings, which `copy.replace` edits."""

        def joined(_: str, fields: Mapping[str | int, object], /) -> object:
            return tuple(fields.values()) if 0 in fields else fields

        return {
            preset.name: msgspec.convert(_folded(((control.steps, control.stated(preset.values.get(control.path, (0,) * control.lanes))) for control in self.controls), joined), self.record)
            for preset in self.settings
        }


class Stage(Part, frozen=True, kw_only=True, eq=False, dict=True):
    """One process that forms or changes a surface, or joins two, and the meters across which a picture shows it."""

    surfaces: int
    role: str
    width: float


# --- [PROPERTIES]


class Channel(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """One property of a baked texel, named in files as `exchange` and in shading models as `inputs`, colors in linear Rec.709."""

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


class Field(msgspec.Struct, frozen=True, kw_only=True):
    """Place of one member in a native record."""

    name: str
    offset: int
    type: str
    pointer: bool
    count: int


class Record(msgspec.Struct, frozen=True, kw_only=True):
    """Layout of one native record."""

    size: int
    fields: tuple[Field, ...]


class Interface(msgspec.Struct, frozen=True, kw_only=True):
    """Records and enumerations of the native library the shaders were listed with."""

    digest: str
    records: Mapping[str, Record]
    cases: Mapping[str, Mapping[str, int]]


class Listing(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Everything a shader library offers."""

    formations: tuple[Stage, ...] = msgspec.field(name="stages")
    components: tuple[Part, ...] = msgspec.field(name="parts")
    properties: tuple[Channel, ...] = msgspec.field(name="channels")
    interface: Interface = Interface(digest="0", records={}, cases={})

    @classmethod
    def read(cls, paths: Iterable[Path], /) -> Outcome[Self]:
        """Decodes the listing of a shader library and those of libraries whose stages join it."""

        def merged(listings: tuple[Self, ...], /) -> Self:
            formations, components = (tuple(chain.from_iterable(rows)) for rows in zip(*((listing.formations, listing.components) for listing in listings), strict=True))
            return msgspec.structs.replace(listings[0], formations=formations, components=components)

        def decoded(path: Path, /) -> Outcome[Self]:
            return catch(Path.read_bytes, exception=OSError)(path).bind(catch(msgspec.json.Decoder(cls).decode, exception=msgspec.DecodeError)).map_error(partial(Fault.of, Reason.UNREADABLE, path))

        return accumulated(map(decoded, paths)).map(merged)

    @cached_property
    def stages(self) -> Mapping[str, Stage]:
        """Stages by name."""
        return {stage.name: stage for stage in self.formations}

    @cached_property
    def parts(self) -> Mapping[str, Part]:
        """Every record a stage may hold by name, stages that lie in others included."""
        return {part.name: part for part in (*self.components, *self.formations)}

    @cached_property
    def channels(self) -> Mapping[str, Channel]:
        """Properties by the name files use."""
        return {channel.exchange: channel for channel in self.properties}

    @cached_property
    def stored(self) -> Mapping[str, Channel]:
        """Properties a texel holds, without those derived from others or naming one lane of a wider property."""

        def spanned(inner: Channel, /) -> bool:
            return any(outer.lanes > inner.lanes and outer.property <= inner.property < outer.property + outer.lanes for outer in self.properties if not outer.derived)

        return {name: channel for name, channel in self.channels.items() if not channel.derived and not spanned(channel)}


# --- [OPERATIONS] -----------------------------------------------------------------------


def _folded[T](rows: Iterable[tuple[tuple[str | int, ...], T]], join: Callable[[str, Mapping[str | int, T]], T], name: str = "", /) -> Mapping[str | int, T]:
    """Groups rows by the first step of their paths, joining what lies deeper into one value, innermost first."""
    groups = {step: tuple((steps[1:], leaf) for steps, leaf in held) for step, held in groupby(rows, key=lambda row: row[0][0])}
    return {step: join(within, _folded(held, join, within)) if held[0][0] else held[0][1] for step, held in groups.items() for within in (step if isinstance(step, str) else name,)}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Cavity", "Channel", "Control", "Curvature", "Image", "Listing", "Noise", "Part", "Plane", "Property", "Stage", "Varying"]
