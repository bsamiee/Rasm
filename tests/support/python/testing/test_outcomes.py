"""Outcomes the assertions refuse, and what they report."""

from enum import StrEnum

from expression import Error, Ok
import pytest

from rasm.records.faults import Fault, Outcome, Reason
from rasm.testing.outcomes import refused, settled

# --- [FIXTURES] -------------------------------------------------------------------------


class _DomainReason(StrEnum):
    """Distinct reason enum sharing a template with `Reason.FAILED` to test identity matching."""

    SAME_TEXT = Reason.FAILED.value


# --- [TESTS] ----------------------------------------------------------------------------


def test_settled_fails_with_all_fault_messages() -> None:
    """`settled` reports every accumulated fault message without internal traceback noise."""
    faults = (*Fault.of(Reason.OUTSIDE, "width", -1, member="> 0"), *Fault.of(Reason.ABSENT, "scene", member="camera"))
    with pytest.raises(pytest.fail.Exception) as caught:
        settled(Error(faults))
    text = str(caught.value)
    assert "width accepts > 0, not -1" in text
    assert "scene holds no camera" in text


@pytest.mark.parametrize(
    "outcome, reason, subject, fragments",
    [
        (Ok("present"), Reason.ABSENT, None, ("ABSENT", "present")),
        (Error(Fault.of(Reason.INVALID, "port", 0)), Reason.OUTSIDE, None, ("OUTSIDE", "INVALID", "port")),
        (Error(Fault.of(Reason.OUTSIDE, "height", -1, member="> 0")), Reason.OUTSIDE, "width", ("width", "height")),
        (Error(Fault.of(Reason.OUTSIDE, "height", -1, member="> 0")), Reason.OUTSIDE, "", ("on ''", "height")),
        (Error(Fault.of(_DomainReason.SAME_TEXT, "job")), Reason.FAILED, None, ("Reason.FAILED", "_DomainReason.SAME_TEXT")),
    ],
    ids=["ok-outcome", "wrong-reason", "wrong-subject", "empty-subject", "different-enum-same-text"],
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
