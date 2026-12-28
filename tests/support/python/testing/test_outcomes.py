"""Outcomes `settled` and `refused` accept, as a wrong one would let every suite pass, and what they say of the others."""

from enum import StrEnum

from expression import Error, Ok
import pytest

from rasm.records.faults import Fault, Outcome, Reason
from rasm.testing.outcomes import refused, settled

# --- [VALUES] ---------------------------------------------------------------------------

_BOTH = (*Fault.of(Reason.INVALID, "a", TypeError("x")), *Fault.of(Reason.FAILED, "", FileNotFoundError("y")))

# --- [TYPES] ----------------------------------------------------------------------------


class _Namesake(StrEnum):
    """Reason of another package with the text of `Reason.FAILED`."""

    FAILED = Reason.FAILED.value


# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize("value", [42, "", None], ids=["number", "empty-text", "nothing"])
def test_settled_gives_back_any_success(value: object) -> None:
    """An empty value is a value."""
    assert settled(Ok(value)) == value


def test_settled_fails_with_the_message_of_every_fault() -> None:
    """A reader learns of both at once."""
    faults = (*Fault.of(Reason.OUTSIDE, "width", -1, member="> 0"), *Fault.of(Reason.ABSENT, "scene", member="camera"))
    with pytest.raises(pytest.fail.Exception, match=r"(?s)width accepts > 0, not -1.*scene holds no camera"):
        settled(Error(faults))


def test_refused_takes_one_fault_that_has_the_reason_the_subject_and_the_cause() -> None:
    """A cause can be a subclass of one of several types, and an empty subject is a subject."""
    assert refused(Error(_BOTH), Reason.FAILED) == _BOTH
    assert refused(Error(_BOTH), Reason.FAILED, subject="", cause=(ValueError, OSError)) == _BOTH


@pytest.mark.parametrize(
    "outcome, reason, subject, cause, told",
    [
        (Ok("present"), Reason.ABSENT, None, None, r"Reason\.ABSENT.*present"),
        (Error(_BOTH), Reason.OUTSIDE, None, None, r"Reason\.OUTSIDE.*INVALID.*FAILED"),
        (Error(_BOTH), Reason.FAILED, "a", None, "on 'a',.*FAILED"),
        (Error(_BOTH[:1]), Reason.INVALID, "", None, "on '',.*INVALID"),
        (Error(_BOTH), Reason.INVALID, None, OSError, "caused by .*OSError.*TypeError"),
        (Error(_BOTH), _Namesake.FAILED, None, None, r"_Namesake\.FAILED.*Reason\.FAILED"),
    ],
    ids=["success", "reason", "subject-of-another-fault", "empty-subject", "cause-of-another-fault", "reason-of-another-package"],
)
def test_refused_fails_for_any_other_outcome(outcome: Outcome[object], reason: StrEnum, subject: str | None, cause: type[Exception] | None, told: str) -> None:
    """Parts met by two faults apart are no match, and the failure tells what was asked for and what came."""
    with pytest.raises(pytest.fail.Exception, match=told):
        refused(outcome, reason, subject=subject, cause=cause)
