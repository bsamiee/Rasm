"""Assertions over successful and refused outcomes."""

from enum import StrEnum

from expression import Error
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
        case _:
            pytest.fail(f"Expected {reason!r} on {'any subject' if subject is None else repr(subject)}, caused by {cause or 'anything'}, got {outcome!r}", pytrace=False)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["refused", "settled"]
