"""Successful outcomes and refusal assertions."""

from enum import StrEnum

from expression import Error, Ok
import pytest

from rasm.records.faults import Fault, Outcome, Reason
from rasm.testing.outcomes import raised, refused, settled

# --- [FIXTURES] -------------------------------------------------------------------------


class _DomainReason(StrEnum):
    """Distinct reason enum sharing a template with `Reason.FAILED` to test identity matching."""

    SAME_TEXT = Reason.FAILED.value


# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize("outcome, expected", [(Ok(42), 42), (Ok(""), ""), (Ok(None), None)], ids=["int", "empty-str", "none"])
def test_settled_and_raised_return_ok_values(outcome: Outcome[object], expected: object) -> None:
    """Both `settled` and `raised` pass through every `Ok` payload unchanged."""
    assert settled(outcome) == expected
    assert raised(outcome) == expected


def test_settled_fails_with_all_fault_messages() -> None:
    """`settled` reports every accumulated fault message without internal traceback noise."""
    faults = (*Fault.of(Reason.OUTSIDE, "width", -1, member="> 0"), *Fault.of(Reason.ABSENT, "scene", member="camera"))
    with pytest.raises(pytest.fail.Exception) as caught:
        settled(Error(faults))
    text = str(caught.value)
    assert "width accepts > 0, not -1" in text
    assert "scene holds no camera" in text


def test_raised_rethrows_exception_cause_and_falls_back_to_settled() -> None:
    """`raised` re-raises a `BaseException` cause directly and fails via `settled` when no exception cause exists."""
    cause = ValueError("broken frame")
    with pytest.raises(ValueError, match="broken frame") as caught:
        raised(Error(Fault.of(Reason.INVALID, "frame", cause)))
    assert caught.value is cause

    with pytest.raises(pytest.fail.Exception, match="frame is invalid"):
        raised(Error(Fault.of(Reason.INVALID, "frame", "not an exception")))


@pytest.mark.parametrize(
    "outcome, reason, subject, expected_count",
    [
        (Error(Fault.of(Reason.OUTSIDE, "width", -5, member="positive")), Reason.OUTSIDE, None, 1),
        (Error(Fault.of(Reason.OUTSIDE, "width", -5, member="positive")), Reason.OUTSIDE, "width", 1),
        (Error((*Fault.of(Reason.ABSENT, "a", member="x"), *Fault.of(Reason.INVALID, "b", "bad"))), Reason.INVALID, "b", 2),
        (Error(Fault.of(Reason.FAILED, "")), Reason.FAILED, "", 1),
    ],
    ids=["single-reason", "single-reason-and-subject", "multi-fault-match", "empty-subject-exact"],
)
def test_refused_returns_faults_for_matching_refusals(outcome: Outcome[object], reason: StrEnum, subject: str | None, expected_count: int) -> None:
    """`refused` accepts matching single or accumulated refusals and returns the full `Faults` tuple."""
    faults = refused(outcome, reason, subject=subject)
    assert len(faults) == expected_count
    assert any(fault.reason is reason and (subject is None or fault.subject == subject) for fault in faults)


@pytest.mark.parametrize(
    "outcome, reason, subject, fragments",
    [
        (Ok("present"), Reason.ABSENT, None, ("ABSENT", "present")),
        (Error(Fault.of(Reason.INVALID, "port", 0)), Reason.OUTSIDE, None, ("OUTSIDE", "INVALID", "port")),
        (Error(Fault.of(Reason.OUTSIDE, "height", -1, member="> 0")), Reason.OUTSIDE, "width", ("width", "height")),
        (Error(Fault.of(_DomainReason.SAME_TEXT, "job")), Reason.FAILED, None, ("Reason.FAILED", "_DomainReason.SAME_TEXT")),
    ],
    ids=["ok-outcome", "wrong-reason", "wrong-subject", "different-enum-same-text"],
)
def test_refused_fails_with_diagnostic_on_mismatch(outcome: Outcome[object], reason: StrEnum, subject: str | None, fragments: tuple[str, ...]) -> None:
    """`refused` rejects `Ok`, wrong reason, wrong subject, and distinct StrEnum sharing template text."""
    with pytest.raises(pytest.fail.Exception) as caught:
        refused(outcome, reason, subject=subject)
    message = str(caught.value)
    assert not (missing := tuple(fragment for fragment in fragments if fragment not in message)), missing


def test_refused_cause_type_matches_same_fault_and_preserves_all_faults() -> None:
    """A cause requirement accepts subclasses and exception-type tuples only on the matching fault."""
    error = Error((*Fault.of(Reason.INVALID, "a", TypeError("x")), *Fault.of(Reason.FAILED, "", FileNotFoundError("y"))))
    assert refused(error, Reason.FAILED, subject="", cause=(ValueError, OSError)) == error.error
    with pytest.raises(pytest.fail.Exception, match="caused by"):
        refused(error, Reason.INVALID, cause=OSError)
