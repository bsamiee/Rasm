"""Declarations a native library was built from, and what each value of its records means to a person."""

from collections.abc import Iterable, Mapping
from functools import cached_property
from itertools import chain
import math
from pathlib import Path
import re
import sys
from typing import Final, Self

import msgspec

from rasm.records.faults import Outcome
from rasm.records.files import RecordFile
from rasm.records.iterables import grouped

# --- [VALUES] ---------------------------------------------------------------------------

_STEP: Final = re.compile(r"\w+")

# --- [TYPES] ----------------------------------------------------------------------------

# --- [DECLARATIONS]


class NativeType(msgspec.Struct, frozen=True):
    """C type and the number of pointer indirections over it."""

    type: str
    pointer: int


class Field(NativeType, frozen=True, kw_only=True):
    """Argument of a native function, or the storage of a single value or an array in a native record. A pointer to a function is one to `void`.

    A list of `field_node` states what its nodes hold: a record of each kind its enumeration `kinds` numbers, or `record` alone. A pointer to
    `void` with a `record` is a buffer of those.
    """

    name: str
    type: str = "void"
    pointer: int = 1
    offset: int = 0
    count: int = 1
    kinds: str = "field_kind"
    record: str | None = None
    counts: str | None = None


class Signature(msgspec.Struct, frozen=True, kw_only=True):
    """Result and arguments of a native function in declaration order, `roles` the enumeration that numbers the resources of one that plans passes."""

    result: NativeType
    parameters: tuple[Field, ...]
    roles: str | None = None

    @property
    def output(self) -> Field:
        """The constructor's destination, before any error."""
        return self.parameters[-2 if self.parameters[-1].name == "error" else -1]


class Record(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Native record layout, absent for an opaque type."""

    size: int | None = None
    alignment: int | None = None
    fields: tuple[Field, ...] = ()

    @cached_property
    def members(self) -> Mapping[str, Field]:
        """Fields a caller fills, by their names in the native declaration."""
        return {field.name: field for field in self.fields if field.name != "reserved"}

    @cached_property
    def counters(self) -> Mapping[str, str]:
        """The member that counts each list, as declared by `counts`, as `volume_count` for `volumes`, or a lone `count` for those beside it."""
        lists = tuple(field.name for field in self.fields if field.pointer or field.count > 1)
        explicit = {field.counts: field.name for field in self.fields if field.counts is not None}
        own = {name: counter for counter in self.members if counter.endswith("_count") and counter not in explicit.values() for name in lists if name.startswith(counter.removesuffix("_count")[:-1])}
        shared = dict.fromkeys(lists, "count") if "count" in self.members and "count" not in explicit.values() else {}
        return {**shared, **own, **explicit}

    @cached_property
    def entries(self) -> Field | None:
        """The one pointer of a record that is a list by itself, a first entry with their count."""
        pointers = tuple(field for field in self.fields if field.pointer and self.counters.get(field.name) == "count")
        return pointers[0] if len(pointers) == 1 else None


class Interface(msgspec.Struct, frozen=True, kw_only=True):
    """Declarations and measured representations a library was built with, its exported functions by name, and by enumeration the records its `kinds` number."""

    digest: str
    records: Mapping[str, Record]
    scalars: Mapping[str, str]
    cases: Mapping[str, Mapping[str, int]]
    kinds: Mapping[str, Mapping[str, int]] = msgspec.field(default_factory=dict)
    functions: Mapping[str, Signature] = msgspec.field(default_factory=dict)


# --- [CONTROLS]


class Choice(msgspec.Struct, frozen=True, kw_only=True):
    """One named value of a control."""

    name: str
    value: int
    title: str = ""
    meaning: str = ""


class Control(msgspec.Struct, frozen=True, kw_only=True):
    """What a record states about one of its values, its unit in the Unified Code for Units of Measure. `when` holds the choice and the `case` of it that a body of a union belongs to."""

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
    when: Mapping[str, str] | None = None

    @property
    def start(self) -> float:
        """Number it starts from where nothing states one, 0 or, where it refuses that, the nearest to 0 in its usual range."""
        if not self.outside(0.0):
            return 0.0
        nearest, ends = (max, (self.least, self.usual_least)) if (self.least or 0.0) > 0.0 else (min, (self.most, self.usual_most))
        return nearest(end for end in ends if end is not None)

    def outside(self, value: float, /) -> bool:
        """Whether a number breaks the limits."""
        return (self.least is not None and value < self.least) or (self.most is not None and value > self.most)


class Preset(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """A named setting of a record, or an entry of a list in one, by path in the record.

    - `values`: Numbers, those at 0 left out and `None` for one without end
    - `rows`: Entries of each list of any length
    - `follows`: Numbers a field answers, each with its field
    - `responses`: Answers a record gives by itself, as the colors of a scale
    """

    name: str = ""
    values: Mapping[str, tuple[float | None, ...]] = msgspec.field(default_factory=dict)
    rows: "Mapping[str, tuple[Preset, ...]]" = msgspec.field(default_factory=dict)
    follows: Mapping[str, Mapping[str, object]] = msgspec.field(default_factory=dict)
    responses: Mapping[str, Mapping[str, object]] = msgspec.field(default_factory=dict)

    @cached_property
    def numbers(self) -> Mapping[str, tuple[float, ...]]:
        """Numeric paths of the setting, `None` replaced by infinity."""
        return {path: tuple(math.inf if lane is None else lane for lane in lanes) for path, lanes in self.values.items()}

    @cached_property
    def stated(self) -> Mapping[str, object]:
        """The setting as a caller states it, member by member, the entries of an array under their numbers."""
        return _nested((tuple(_STEP.findall(path)), value) for path, value in chain(self.numbers.items(), self.rows.items(), self.responses.items(), self.follows.items()))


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

    def stands(self, name: str, stated: Mapping[str, object], /) -> bool:
        """Whether a member holds anything under stated values, as of the bodies of a union the one whose case they take does."""
        when = self.controls[name].when if name in self.controls else None
        if when is None:
            return True
        cases = {choice.name: choice.value for choice in self.controls[when["path"]].cases}
        chosen = stated.get(when["path"], 0)
        number = cases.get(chosen, 0) if isinstance(chosen, str) else chosen[0] if isinstance(chosen, tuple) else chosen
        return number == cases[when["case"]]


class Listing(msgspec.Struct, frozen=True, kw_only=True, dict=True):
    """Everything a library states about itself, readable on a machine that cannot run it."""

    interface: Interface
    records: tuple[Description, ...] = ()

    @classmethod
    def read(cls, path: Path, /) -> Outcome[Self]:
        """Reads the listing beside a library, or where `installed` finds it."""
        return RecordFile(path=installed(path), decoder=msgspec.json.Decoder(cls)).read()

    @cached_property
    def descriptions(self) -> Mapping[str, Description]:
        """Described records by their native names."""
        return {record.name: record for record in self.records}

    def numbers(self, record: str, name: str, /) -> Mapping[str, tuple[float, ...]]:
        """Returns the numeric lanes of a named preset by member path."""
        return self.descriptions[record].presets[name].numbers


# --- [OPERATIONS] -----------------------------------------------------------------------


def installed(path: Path, /) -> Path:
    """Finds a file of a package, which an editable install puts into its environment and not beside the modules it links to."""
    roots = tuple(map(Path, sys.path))
    places = (root / path.relative_to(base) for base in roots if path.is_relative_to(base) for root in roots)
    return next(filter(Path.is_file, chain((path,), places)), path)


def _nested(rows: Iterable[tuple[tuple[str, ...], object]], /) -> dict[str, object]:
    """Builds the record that holds a value at each path, a vector lane by lane where one of its lanes stands apart."""

    def joined(parts: tuple[tuple[tuple[str, ...], object], ...], /) -> object:
        whole = next((value for steps, value in reversed(parts) if not steps), None)
        within = tuple(part for part in parts if part[0])
        lanes = (((str(index),), lane) for index, lane in enumerate(whole if isinstance(whole, tuple) else ()))
        return _nested((*lanes, *within)) if within else whole

    return {step: joined(parts) for step, parts in grouped((steps[0], (steps[1:], value)) for steps, value in rows).items()}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Choice", "Control", "Description", "Field", "Interface", "Listing", "NativeType", "Preset", "Record", "Signature", "installed"]
