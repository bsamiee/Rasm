"""Outcomes `refused` accepts, as a wrong one would let every suite pass."""

from enum import StrEnum

from expression import Error, Ok
import pytest

from rasm.records.faults import Fault, Outcome, Reason
from rasm.testing.outcomes import refused

# --- [VALUES] ---------------------------------------------------------------------------

_BOTH = (*Fault.of(Reason.INVALID, "a", TypeError("x")), *Fault.of(Reason.FAILED, "", FileNotFoundError("y")))

# --- [TYPES] ----------------------------------------------------------------------------


class _Namesake(StrEnum):
    """Reason of another package with the text of `Reason.FAILED`."""

    FAILED = Reason.FAILED.value


# --- [TESTS] ----------------------------------------------------------------------------


def test_refused_takes_one_fault_that_has_the_reason_the_subject_and_the_cause() -> None:
    """A cause can be a subclass of one of several types, and an empty subject is a subject."""
    assert refused(Error(_BOTH), Reason.FAILED, subject="", cause=(ValueError, OSError)) == _BOTH


@pytest.mark.parametrize(
    "outcome, reason, subject, cause",
    [
        (Ok("present"), Reason.FAILED, None, None),
        (Error(_BOTH), Reason.OUTSIDE, None, None),
        (Error(_BOTH), Reason.FAILED, "a", None),
        (Error(_BOTH[:1]), Reason.INVALID, "", None),
        (Error(_BOTH), Reason.INVALID, None, OSError),
        (Error(_BOTH), _Namesake.FAILED, None, None),
    ],
    ids=["success", "reason", "subject-of-another-fault", "empty-subject", "cause-of-another-fault", "reason-of-another-package"],
)
def test_refused_fails_for_any_other_outcome(outcome: Outcome[object], reason: StrEnum, subject: str | None, cause: type[Exception] | None) -> None:
    """Parts met by two faults apart are no match."""
    with pytest.raises(pytest.fail.Exception):
        refused(outcome, reason, subject=subject, cause=cause)
