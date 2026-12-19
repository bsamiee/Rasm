"""Faults, their reasons, and result accumulation."""

__lazy_modules__ = ("expression",)

from collections.abc import Callable, Iterable
from datetime import date
from enum import StrEnum
from functools import partial, singledispatch
import os
import reprlib
from string import Formatter
import sys
import traceback
from types import FunctionType
from typing import Final, overload, override

from expression import Error, Ok, option, Result, try_downcast
import msgspec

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


# --- [MODELS] ---------------------------------------------------------------------------


class _Bounded(reprlib.Repr):
    """`reprlib` text with its container bounds and no cut of a name or reference, a NumPy array or its subclass as its `str`, matched by class name so NumPy stays unloaded."""

    @override
    def repr_instance(self, x: object, level: int) -> str:
        """Returns an array's text without its constructor, and any other instance's `repr`."""
        return str(x) if any(f"{kind.__module__}.{kind.__qualname__}" == "numpy.ndarray" for kind in type(x).__mro__) else super().repr_instance(x, level)


class Fault(msgspec.Struct, frozen=True, kw_only=True):
    """Refused or unmet operation, its subject and member held as the text they showed when it was built."""

    reason: StrEnum
    subject: str
    member: str | None = None
    cause: object | None = None

    @property
    def message(self) -> str:
        """Report text of the fault."""
        return self.filled(self.reason)

    def filled(self, template: str, /) -> str:
        """Returns a message template with the fault fields filled, the form a translated template takes, and a cause it names no field for as a following sentence."""
        cause = "".join(traceback.format_exception_only(self.cause, show_group=True)).rstrip() if isinstance(self.cause, BaseExceptionGroup) else self.cause
        text = template.format(subject=self.subject, member=self.member, cause=cause)
        return text if cause is None or any(field == "cause" for _, field, _, _ in Formatter().parse(template)) else f"{text}. {cause}"

    @classmethod
    def of(cls, reason: StrEnum, subject: object, cause: object | None = None, /, *, member: object | None = None) -> Faults:
        """Returns a one-fault tuple over the text subject and member show now, the refused value or caught error as cause."""
        return (cls(reason=reason, subject=shown(subject), member=None if member is None else shown(member), cause=cause),)


# --- [CONSTANTS] ------------------------------------------------------------------------

_BOUNDED: Final = _Bounded(maxstring=sys.maxsize, maxother=sys.maxsize)

# --- [OPERATIONS] -----------------------------------------------------------------------


@singledispatch
def shown(value: object, /) -> str:
    """Returns the text of a fault value: each registered kind through its own text, any other value through `reprlib` with its container bounds and no cut of a name or reference."""
    return _BOUNDED.repr(value)


shown.register(str, str.__str__)
shown.register(os.PathLike, os.fsdecode)
shown.register(type | FunctionType, lambda value: value.__qualname__)
shown.register(date, str)


def accumulated[T](results: Iterable[Outcome[T]]) -> Outcome[tuple[T, ...]]:
    """Combines results, keeping every fault in input order."""
    held = tuple(results)
    match tuple(fault for result in held if isinstance(result, Error) for fault in result.error):
        case (head, *rest):
            return Error((head, *rest))
        case _:
            return Ok(tuple(result.ok for result in held if isinstance(result, Ok)))


@overload
def paired[A, B](a: Outcome[A], b: Outcome[B], /) -> Outcome[tuple[A, B]]: ...
@overload
def paired[A, B, C](a: Outcome[A], b: Outcome[B], c: Outcome[C], /) -> Outcome[tuple[A, B, C]]: ...
@overload
def paired[A, B, C, D](a: Outcome[A], b: Outcome[B], c: Outcome[C], d: Outcome[D], /) -> Outcome[tuple[A, B, C, D]]: ...
@overload
def paired[A, B, C, D, E](a: Outcome[A], b: Outcome[B], c: Outcome[C], d: Outcome[D], e: Outcome[E], /) -> Outcome[tuple[A, B, C, D, E]]: ...
@overload
def paired[A, B, C, D, E, G](a: Outcome[A], b: Outcome[B], c: Outcome[C], d: Outcome[D], e: Outcome[E], g: Outcome[G], /) -> Outcome[tuple[A, B, C, D, E, G]]: ...
def paired(*results: Outcome[object]) -> Outcome[tuple[object, ...]]:
    """Combines two to six results into one tuple, keeping every fault in input order."""
    return accumulated(results)


@overload
def combined[A, B, R](join: Callable[[A, B], R], a: Outcome[A], b: Outcome[B], /) -> Outcome[R]: ...
@overload
def combined[A, B, C, R](join: Callable[[A, B, C], R], a: Outcome[A], b: Outcome[B], c: Outcome[C], /) -> Outcome[R]: ...
@overload
def combined[A, B, C, D, R](join: Callable[[A, B, C, D], R], a: Outcome[A], b: Outcome[B], c: Outcome[C], d: Outcome[D], /) -> Outcome[R]: ...
@overload
def combined[A, B, C, D, E, R](join: Callable[[A, B, C, D, E], R], a: Outcome[A], b: Outcome[B], c: Outcome[C], d: Outcome[D], e: Outcome[E], /) -> Outcome[R]: ...
@overload
def combined[A, B, C, D, E, G, R](join: Callable[[A, B, C, D, E, G], R], a: Outcome[A], b: Outcome[B], c: Outcome[C], d: Outcome[D], e: Outcome[E], g: Outcome[G], /) -> Outcome[R]: ...
def combined[*Ts, R](join: Callable[[*Ts], R], /, *results: Outcome[object]) -> Outcome[R]:
    """Applies `join` to the values of two to six results, keeping every fault in input order, so each part enters as a named parameter."""
    return accumulated(results).map(lambda values: join(*values))


@overload
def joined[A, B, R](step: Callable[[A, B], Outcome[R]], a: Outcome[A], b: Outcome[B], /) -> Outcome[R]: ...
@overload
def joined[A, B, C, R](step: Callable[[A, B, C], Outcome[R]], a: Outcome[A], b: Outcome[B], c: Outcome[C], /) -> Outcome[R]: ...
@overload
def joined[A, B, C, D, R](step: Callable[[A, B, C, D], Outcome[R]], a: Outcome[A], b: Outcome[B], c: Outcome[C], d: Outcome[D], /) -> Outcome[R]: ...
@overload
def joined[A, B, C, D, E, R](step: Callable[[A, B, C, D, E], Outcome[R]], a: Outcome[A], b: Outcome[B], c: Outcome[C], d: Outcome[D], e: Outcome[E], /) -> Outcome[R]: ...
@overload
def joined[A, B, C, D, E, G, R](step: Callable[[A, B, C, D, E, G], Outcome[R]], a: Outcome[A], b: Outcome[B], c: Outcome[C], d: Outcome[D], e: Outcome[E], g: Outcome[G], /) -> Outcome[R]: ...
def joined[*Ts, R](step: Callable[[*Ts], Outcome[R]], /, *results: Outcome[object]) -> Outcome[R]:
    """Runs a fallible `step` on the values of two to six results, keeping every fault of the results in input order, then the step's."""
    return accumulated(results).bind(lambda values: step(*values))


def typed[T](kind: type[T], subject: object, value: object, /) -> Outcome[T]:
    """Returns value narrowed to kind, `OUTSIDE` fault naming the kind and the class found."""
    return option.of_optional(try_downcast(kind, value)).to_result_with(partial(Fault.of, Reason.OUTSIDE, subject, type(value), member=kind))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Fault", "Faults", "Outcome", "Reason", "accumulated", "combined", "joined", "paired", "shown", "typed"]
