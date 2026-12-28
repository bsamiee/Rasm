"""Assertions over successful and refused outcomes."""

from enum import StrEnum

from expression import Error, Ok
import pytest

from rasm.records.faults import Faults, Outcome

# --- [OPERATIONS] -----------------------------------------------------------------------


def settled[T](outcome: Outcome[T], /) -> T:
    """Returns the success value or fails the test with every fault message in order."""
    return outcome.default_with(lambda faults: pytest.fail("\n".join(fault.message for fault in faults), pytrace=False))


def refused(outcome: Outcome[object], reason: StrEnum, /, *, subject: str | None = None, cause: type[object] | tuple[type[object], ...] | None = None) -> Faults:
    """Requires one fault to match the enum member and any supplied exact subject text and cause type.

    Returns:
        The original fault tuple in input order.
    """
    match outcome:
        case Error(faults) if any(fault.reason is reason and (subject is None or fault.subject == subject) and (cause is None or isinstance(fault.cause, cause)) for fault in faults):
            return faults
        case Error(faults):
            report = "\n".join(f"  - {_refusal_label(fault.reason, fault.subject)}{f' (cause type {type(fault.cause)})' if cause is not None else ''}: {fault.message}" for fault in faults)
            actual = f"got:\n{report}"
        case Ok(value):
            actual = f"got Ok({value!r})"
    expected = f"{_refusal_label(reason, subject)}{f' caused by {cause}' if cause is not None else ''}"
    pytest.fail(f"Expected refusal {expected}, {actual}", pytrace=False)


def _refusal_label(reason: StrEnum, subject: str | None, /) -> str:
    kind = type(reason)
    return f"{kind.__module__}.{kind.__qualname__}.{reason.name}{f' on {subject!r}' if subject is not None else ''}"


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["refused", "settled"]
