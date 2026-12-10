"""Outcomes a test step settles, each value returned or the test failed with its faults."""

from enum import StrEnum

from expression import Error, Ok
import pytest

from rasm_records import Faults, Outcome

# --- [OPERATIONS] -----------------------------------------------------------------------


def settled[T](outcome: Outcome[T], /) -> T:
    """Returns the value of an outcome, or fails the test with each fault's report text.

    Returns:
        The value of an `Ok` outcome.
    """
    match outcome:
        case Ok(value):
            return value
        case Error(faults):
            pytest.fail("\n".join(fault.message for fault in faults), pytrace=False)


def raised[T](outcome: Outcome[T], /) -> T:
    """Returns the value of an outcome, or raises the exception its first fault holds as cause, a fault holding none settled as `settled` does.

    Returns:
        The value of an `Ok` outcome.
    """
    match outcome:
        case Error((first, *_)) if isinstance(first.cause, BaseException):
            raise first.cause
        case _:
            return settled(outcome)


def refused(outcome: Outcome[object], reason: StrEnum, /, *, subject: str | None = None, cause: type[BaseException] | tuple[type[BaseException], ...] | None = None) -> Faults:
    """Asserts that an outcome failed with a fault matching `reason`, optional `subject`, and optional exception `cause` type, returning all faults.

    Returns:
        The non-empty tuple of faults on a matching refusal.
    """
    expected = f"{type(reason).__name__}.{reason.name}" if subject is None else f"{type(reason).__name__}.{reason.name} on {subject!r}"
    expected += f" caused by {cause}" if cause is not None else ""
    match outcome:
        case Error(faults) if any(fault.reason is reason and (subject is None or fault.subject == subject) and (cause is None or isinstance(fault.cause, cause)) for fault in faults):
            return faults
        case Error(faults):
            actual = "\n".join(f"  - {type(fault.reason).__name__}.{fault.reason.name} on {fault.subject!r}: {fault.message}" for fault in faults)
            pytest.fail(f"Expected refusal {expected}, got:\n{actual}", pytrace=False)
        case Ok(value):
            pytest.fail(f"Expected refusal {expected}, got Ok({value!r})", pytrace=False)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["raised", "refused", "settled"]
