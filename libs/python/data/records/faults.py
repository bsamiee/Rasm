"""Faults, their reasons, and results read together."""

__lazy_modules__ = ("difflib", "expression")

from collections.abc import Callable, Iterable, Mapping
from datetime import date
from difflib import get_close_matches
from enum import StrEnum
from functools import singledispatch
import os
import reprlib
from string import Formatter
import sys
import traceback
from types import FunctionType
from typing import Final, overload, override

from expression import Error, Nothing, Ok, Option, Result, Some
import msgspec
from typing_extensions import TypeForm

# --- [TYPES] ----------------------------------------------------------------------------

type Faults = tuple[Fault, *tuple[Fault, ...]]
type Outcome[T] = Result[T, Faults]


class Reason(StrEnum):
    """Refusal kinds, each value the report template of its fault, a cause the template names no field for following it as a sentence."""

    OUTSIDE = "{subject} accepts {member}, not {cause}"
    INVALID = "{subject} is invalid"
    ABSENT = "{subject} holds no {member}"
    UNMET = "{subject} misses {member}"
    FAILED = "{subject} failed"
    UNREADABLE = "{subject} is unreadable"
    UNWRITABLE = "{subject} is unwritable"
    LOCKED = "{subject} is already locked"


class Fault(msgspec.Struct, frozen=True, kw_only=True):
    """Refused or unmet operation, its subject and member held as the text they showed when it was built."""

    reason: StrEnum
    subject: str
    member: str | None = None
    cause: object | None = None

    @classmethod
    def of(cls, reason: StrEnum, subject: object, cause: object | None = None, /, *, member: object | None = None) -> Faults:
        """Returns a one-fault tuple over the text subject and member show now, the refused value or caught error as cause."""
        return (cls(reason=reason, subject=shown(subject), member=None if member is None else shown(member), cause=cause),)

    @property
    def message(self) -> str:
        """Report text of the fault."""
        return self.filled(self.reason)

    def filled(self, template: str, /) -> str:
        """Returns a message template with the fault fields filled, the form a translated template takes, and a cause it names no field for as a following sentence."""
        cause = "".join(traceback.format_exception_only(self.cause, show_group=True)).rstrip() if isinstance(self.cause, BaseExceptionGroup) else self.cause
        text = template.format(subject=self.subject, member=self.member, cause=cause)
        return text if cause is None or _references(template, "cause") else f"{text}. {cause}"


class _Combined[*Ts](msgspec.Struct, frozen=True):
    """Values of independent results, or the faults of each that failed in argument order."""

    outcome: Outcome[tuple[*Ts]]

    def map[R](self, join: Callable[[*Ts], R], /) -> Outcome[R]:
        """Returns what `join` builds from the values."""
        return self.outcome.map(lambda values: join(*values))

    def bind[R](self, step: Callable[[*Ts], Outcome[R]], /) -> Outcome[R]:
        """Runs a step that can fail on the values."""
        return self.outcome.bind(lambda values: step(*values))


class _Bounded(reprlib.Repr):
    """Bounded containers with complete strings and NumPy's array display."""

    @override
    def repr_instance(self, x: object, level: int) -> str:
        """Returns an array's text without its constructor, and any other instance's `repr`."""
        array_type = getattr(sys.modules.get("numpy"), "ndarray", ())
        return str(x) if isinstance(x, array_type) else super().repr_instance(x, level)


# --- [VALUES] ---------------------------------------------------------------------------

_BOUNDED: Final = _Bounded(maxstring=sys.maxsize, maxother=sys.maxsize)

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [TEXT]


@singledispatch
def shown(value: object, /) -> str:
    """Returns the text of a fault value: each registered kind through its own text, any other value through `reprlib` with its container bounds and no cut of a name or reference."""
    return _BOUNDED.repr(value)


def _printable(value: str | os.PathLike[str] | os.PathLike[bytes], /) -> str:
    """Keeps text and paths as they read, with an escape for each byte of a file name that is no UTF-8, as no log, terminal or JSON file takes it."""
    return os.fsdecode(value).encode(errors="backslashreplace").decode()


shown.register(str | os.PathLike, _printable)
shown.register(type | FunctionType, lambda value: value.__qualname__)
shown.register(date, str)


def _references(template: str, name: str, /) -> bool:
    return any(
        field == name or field.startswith((f"{name}.", f"{name}[")) or (bool(spec) and _references(spec, name))
        for _, field, spec, _ in Formatter().parse(template)
        if field is not None and spec is not None
    )


# --- [RESULTS]


def completed[T](results: Iterable[Outcome[T]], /) -> Outcome[tuple[T, ...]]:
    """Reads results up to the first fault, so a lazy source starts no later operation."""
    held: list[T] = []
    for result in results:
        if isinstance(result, Error):
            return result
        held.append(result.ok)
    return Ok(tuple(held))


def accumulated[T](results: Iterable[Outcome[T]], /) -> Outcome[tuple[T, ...]]:
    """Reads every result, keeping every fault in input order."""
    remaining = iter(results)
    return completed(remaining).map_error(lambda faults: (faults[0], *faults[1:], *(fault for result in remaining if isinstance(result, Error) for fault in result.error)))


def keyed[K, V](results: Iterable[tuple[K, Outcome[V]]], /) -> Outcome[dict[K, V]]:
    """Reads the result of each key, keeping every fault in input order. A repeated key takes its last value."""
    return accumulated(result.map(lambda value, key=key: (key, value)) for key, result in results).map(dict[K, V])


@overload
def combined[A, B](a: Outcome[A], b: Outcome[B], /) -> _Combined[A, B]: ...
@overload
def combined[A, B, C](a: Outcome[A], b: Outcome[B], c: Outcome[C], /) -> _Combined[A, B, C]: ...
@overload
def combined[A, B, C, D](a: Outcome[A], b: Outcome[B], c: Outcome[C], d: Outcome[D], /) -> _Combined[A, B, C, D]: ...
@overload
def combined[A, B, C, D, E](a: Outcome[A], b: Outcome[B], c: Outcome[C], d: Outcome[D], e: Outcome[E], /) -> _Combined[A, B, C, D, E]: ...
@overload
def combined[A, B, C, D, E, G](a: Outcome[A], b: Outcome[B], c: Outcome[C], d: Outcome[D], e: Outcome[E], g: Outcome[G], /) -> _Combined[A, B, C, D, E, G]: ...
def combined(*results: Outcome[object]) -> _Combined[*tuple[object, ...]]:
    """Reads two to six independent results together, `map` and `bind` on the answer passing each value as its own argument."""
    return _Combined(accumulated(results))


@overload
def present[T](subject: object, member: object, value: Option[T], /) -> Outcome[T]: ...
@overload
def present[T](subject: object, member: object, value: T | None, /) -> Outcome[T]: ...
def present(subject: object, member: object, value: object, /) -> Outcome[object]:
    """Returns the value an option or an optional holds, `ABSENT` fault naming the member its subject lacks."""
    match value:
        case Some(held):
            return Ok(held)
        case None | Nothing():
            return Error(Fault.of(Reason.ABSENT, subject, member=member))
        case _:
            return Ok(value)


def named[T](subject: object, name: str, held: Mapping[str, T], /, *, suggestions: int = 5) -> Outcome[T]:
    """Returns the named entry or an `ABSENT` fault listing the alternatives. Beyond twice the suggestion count only the closest names appear, and zero omits them."""
    if name in held:
        return Ok(held[name])
    names = None
    if held and suggestions > 0:
        names = f"Nearest: {', '.join(get_close_matches(name, held, n=suggestions, cutoff=0.0))}" if len(held) > 2 * suggestions else f"Fits: {', '.join(held)}"
    return Error(Fault.of(Reason.ABSENT, subject, names, member=name))


def typed[T](kind: type[T], subject: object, value: object, /) -> Outcome[T]:
    """Returns value narrowed to kind, `OUTSIDE` fault naming the kind and the class found."""
    return Ok(value) if isinstance(value, kind) else Error(Fault.of(Reason.OUTSIDE, subject, type(value), member=kind))


def converted_value[T](kind: TypeForm[T], subject: object, value: object, /) -> Outcome[T]:
    """Returns value converted to a type msgspec reads, `INVALID` fault holding the type or constraint it misses."""
    try:
        return Ok(msgspec.convert(value, kind))
    except msgspec.ValidationError as error:
        return Error(Fault.of(Reason.INVALID, subject, error))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Fault", "Faults", "Outcome", "Reason", "accumulated", "combined", "completed", "converted_value", "keyed", "named", "present", "shown", "typed"]
