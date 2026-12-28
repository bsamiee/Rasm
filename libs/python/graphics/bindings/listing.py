"""Declarations a native library was built from, and what each value of its records means to a person."""

from collections.abc import Mapping
from difflib import get_close_matches
from functools import cached_property
from pathlib import Path
from typing import Self

from expression import Error, Ok
import msgspec

from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.files import RecordFile

# --- [TYPES] ----------------------------------------------------------------------------

# --- [DECLARATIONS]


class NativeType(msgspec.Struct, frozen=True):
    """C type and the number of pointer indirections over it, a function pointer being a pointer to `void`."""

    type: str
    pointer: int


class Parameter(NativeType, frozen=True):
    """One named argument of a native function."""

    name: str


class Field(Parameter, frozen=True, tag="field", tag_field="kind"):
    """Storage of a single value or an array in a native record."""

    offset: int
    count: int


class Signature(msgspec.Struct, frozen=True, kw_only=True):
    """Result and arguments of a native function in declaration order, `roles` the enumeration that numbers the resources of one that plans passes."""

    result: NativeType
    parameters: tuple[Parameter, ...]
    roles: str | None = None


class Function(Signature, frozen=True, kw_only=True, tag="function", tag_field="kind"):
    """One function pointer in a table of functions."""

    name: str
    offset: int


class Record(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Native record layout, absent for an opaque type."""

    size: int | None = None
    alignment: int | None = None
    fields: tuple[Field | Function, ...] = ()

    @cached_property
    def members(self) -> Mapping[str, Field]:
        """Data fields a caller fills, by their names in the native declaration."""
        return {field.name: field for field in self.fields if isinstance(field, Field) and field.name != "reserved"}

    @cached_property
    def functions(self) -> Mapping[str, Function]:
        """Functions of a table a library hands out, by their names in it."""
        return {field.name: field for field in self.fields if isinstance(field, Function)}


class Interface(msgspec.Struct, frozen=True, kw_only=True):
    """Declarations and measured representations a library was built with.

    `functions` holds what it exports by name. A library that hands out a table of functions states it among `records`.
    """

    digest: str
    records: Mapping[str, Record]
    scalars: Mapping[str, str]
    cases: Mapping[str, Mapping[str, int]]
    functions: Mapping[str, Signature] = msgspec.field(default_factory=dict)


# --- [CONTROLS]


class Choice(msgspec.Struct, frozen=True, kw_only=True):
    """One named value of a control."""

    name: str
    value: int
    title: str = ""
    meaning: str = ""


class Control(msgspec.Struct, frozen=True, kw_only=True):
    """What a record states about one of its values, its unit in the Unified Code for Units of Measure."""

    path: str
    kind: str
    title: str = ""
    meaning: str = ""
    subject: str = ""
    code: str = "1"
    lanes: int = 1
    count: int | None = None
    part: str | None = None
    cases: tuple[Choice, ...] = ()
    least: float | None = None
    most: float | None = None
    usual_least: float | None = None
    usual_most: float | None = None
    supplied: bool = False

    def outside(self, value: float, /) -> bool:
        """Whether a number breaks the limits."""
        return (self.least is not None and value < self.least) or (self.most is not None and value > self.most)


class Preset(msgspec.Struct, frozen=True, kw_only=True):
    """A named setting of a record, by path in the record, those at 0 left out. `follows` holds the numbers a field answers, each with its field."""

    name: str
    values: Mapping[str, tuple[float, ...]] = msgspec.field(default_factory=dict)
    follows: Mapping[str, Mapping[str, object]] = msgspec.field(default_factory=dict)


class Description(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """What a record means, with its controls in their order and its presets."""

    name: str
    title: str = ""
    meaning: str = ""
    parameters: tuple[Control, ...] = ()
    settings: tuple[Preset, ...] = msgspec.field(name="presets", default=())

    @cached_property
    def controls(self) -> Mapping[str, Control]:
        """Controls by the names of their members."""
        return {control.path: control for control in self.parameters}

    @cached_property
    def presets(self) -> Mapping[str, Preset]:
        """Presets by name."""
        return {preset.name: preset for preset in self.settings}


class Listing(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Everything a library states about itself, readable on a machine that cannot run it."""

    interface: Interface
    records: tuple[Description, ...] = ()

    @classmethod
    def read(cls, path: Path, /) -> Outcome[Self]:
        """Reads the listing beside a library."""
        return RecordFile(path=path, decoder=msgspec.json.Decoder(cls)).read()

    @cached_property
    def descriptions(self) -> Mapping[str, Description]:
        """Described records by their native names."""
        return {record.name: record for record in self.records}


# --- [OPERATIONS] -----------------------------------------------------------------------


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

__all__ = ["Choice", "Control", "Description", "Interface", "Listing", "Preset", "Record", "named"]
