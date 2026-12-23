"""Record field domains, record bases, dated histories, record lenses, and the words of a name."""

from collections.abc import Callable
import datetime
from functools import reduce
from itertools import accumulate
import math
import re
import sys
from types import MemberDescriptorType
from typing import Annotated, Self

from expression import NOTHING, Option, Some
from expression.collections import seq
import msgspec

# --- [TYPES] ----------------------------------------------------------------------------

# --- [ALIASES]

type Finite = Annotated[float, msgspec.Meta(ge=-sys.float_info.max, le=sys.float_info.max)]
type Unit = Annotated[float, msgspec.Meta(ge=0.0, le=1.0)]
type Percent = Annotated[float, msgspec.Meta(ge=0.0, le=100.0)]
type Positive = Annotated[float, msgspec.Meta(ge=sys.float_info.min, le=sys.float_info.max)]
type NonNegative = Annotated[float, msgspec.Meta(ge=0.0, le=sys.float_info.max)]
type AtLeastOne = Annotated[float, msgspec.Meta(ge=1.0, le=sys.float_info.max)]
type Bearing = Annotated[float, msgspec.Meta(ge=-math.pi, le=math.pi)]
type Inclination = Annotated[float, msgspec.Meta(ge=-math.pi / 2.0, le=math.pi / 2.0)]
type Count = Annotated[int, msgspec.Meta(ge=1)]
type Name = Annotated[str, msgspec.Meta(min_length=1)]
type Lens = tuple[object, ...]

# --- [BASES]


class Frozen(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Record whose array fields, held directly or in an option, are read-only from construction."""

    def __post_init__(self) -> None:
        """Marks every array field read-only."""
        ndarray = getattr(sys.modules.get("numpy"), "ndarray", ())
        seq.iter(lambda array: array.setflags(write=False))(array for value in msgspec.structs.astuple(self) if isinstance(array := value.some if isinstance(value, Some) else value, ndarray))


class Case(msgspec.Struct, frozen=True, kw_only=True, tag_field="kind", tag=True):
    """Union case record tagged by its class name."""


# --- [HISTORY]


class Retention(msgspec.Struct, frozen=True, kw_only=True):
    """History capacity in entries and the interval within which a new entry merges into the nearest past."""

    capacity: Annotated[int, msgspec.Meta(ge=0)] = 10
    interval: datetime.timedelta = datetime.timedelta(seconds=5)


class Dated[T](msgspec.Struct, frozen=True, kw_only=True):
    """Value with the moment it entered a history."""

    moment: Annotated[datetime.datetime, msgspec.Meta(tz=True)]
    value: T


class History[T](msgspec.Struct, frozen=True, kw_only=True):
    """Past and future entries nearest first."""

    past: tuple[Dated[T], ...] = ()
    future: tuple[Dated[T], ...] = ()

    def add(self, entry: Dated[T], retention: Retention) -> Self:
        """Adds entry as the nearest past, dropping the future and older entries of its value, or moves a differing nearest past to its moment inside the merge interval."""
        match self.past:
            case (head, *rest) if not self.future and head.value != entry.value and datetime.timedelta() <= entry.moment - head.moment < retention.interval:
                past = (msgspec.structs.replace(head, moment=entry.moment), *rest)
            case _:
                past = (entry, *(held for held in self.past if held.value != entry.value))
        return msgspec.structs.replace(self, past=past[: retention.capacity], future=())

    def at(self, offset: int) -> Option[Dated[T]]:
        """Returns the entry at a signed one-based offset, past for positive and future for negative, `NOTHING` at zero or past either end."""
        source, distance = self.past if offset > 0 else self.future, abs(offset)
        return Some(source[distance - 1]) if 0 < distance <= len(source) else NOTHING

    def step(self, offset: int, current: Dated[T], retention: Retention) -> Option[tuple[T, Self, Self]]:
        """Returns the value at a signed one-based offset, the history arriving there, and the history a refused write keeps, both holding current."""
        match self.at(offset):
            case Some(entry):
                order, distance = 1 if offset > 0 else -1, abs(offset)
                source, other = (self.past, self.future)[::order]
                histories = ((source[distance:], (*reversed(source[: distance - 1]), current, *other)), (source, (current, *other)))
                arrived, kept = (msgspec.structs.replace(self, past=past, future=future) for near, far in histories for past, future in ((near, far[: retention.capacity])[::order],))
                return Some((entry.value, arrived, kept))
            case _:
                return NOTHING

    def remove(self, value: T) -> Self:
        """Removes the entries holding value."""
        past, future = (tuple(entry for entry in entries if entry.value != value) for entries in (self.past, self.future))
        return msgspec.structs.replace(self, past=past, future=future)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [NAMES]


def words(name: str, /) -> tuple[str, ...]:
    """Returns the words a name spells, each case change, digit run, and separator a boundary, an acronym run kept whole (`HDRTone` as `HDR`, `Tone`)."""
    return tuple(re.findall(r"[A-Z]+(?![a-z])|[A-Z]?[a-z]+|[0-9]+", name))


def label(name: str, /) -> str:
    """Formats a name as title-cased words and preserves acronyms."""
    return " ".join(word if word.isupper() else word.capitalize() for word in words(name))


# --- [LENSES]


def _selected(held: Option[object], step: object) -> Option[object]:
    match held, step:
        case Some(msgspec.Struct() as owner), MemberDescriptorType() as field if isinstance(owner, field.__objclass__):
            return Some(field.__get__(owner))
        case Some(tuple(items)), int(index) if 0 <= index < len(items):
            return Some(items[index])
        case _:
            return NOTHING


def focused[V](kind: type[V], value: object, lens: Lens) -> Option[V]:
    """Returns the `kind` value a lens of struct fields and 0-based tuple indexes reaches, `NOTHING` where a step or the value's class misses."""
    match reduce(_selected, lens, Some(value)):
        case Some(found) if isinstance(found, kind):
            return Some(found)
        case _:
            return NOTHING


def amended[T: msgspec.Struct, V](kind: type[V], record: T, lens: Lens, change: Callable[[V], object]) -> Option[T]:
    """Returns record with the `kind` value a lens reaches replaced by its change, every enclosing struct and tuple rebuilt, `NOTHING` where a step or the value's class misses."""
    initial: Option[object] = Some(record)
    path = tuple(accumulate(lens, _selected, initial=initial))

    def replaced(value: object, slot: tuple[Option[object], object], /) -> object:
        match slot:
            case Some(msgspec.Struct() as owner), MemberDescriptorType() as field:
                return msgspec.structs.replace(owner, **{field.__name__: value})
            case Some(tuple(items)), int(index):
                return (*items[:index], value, *items[index + 1 :])
            case _:
                raise TypeError(slot)

    match path[-1]:
        case Some(found) if isinstance(found, kind):
            rebuilt = reduce(replaced, zip(reversed(path[:-1]), reversed(lens), strict=False), change(found))
            return Some(rebuilt) if isinstance(rebuilt, type(record)) else NOTHING
        case _:
            return NOTHING


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = [
    "AtLeastOne",
    "Bearing",
    "Case",
    "Count",
    "Dated",
    "Finite",
    "Frozen",
    "History",
    "Inclination",
    "Lens",
    "Name",
    "NonNegative",
    "Percent",
    "Positive",
    "Retention",
    "Unit",
    "amended",
    "focused",
    "label",
    "words",
]
