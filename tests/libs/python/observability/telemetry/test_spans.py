"""Status `record_result` gives a span."""

from expression import Error, Ok
from opentelemetry.sdk.trace import ReadableSpan, TracerProvider
from opentelemetry.trace import StatusCode
import pytest

from rasm.records.faults import Fault, Outcome, Reason
from rasm.telemetry.spans import record_result

# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize(
    "result,expected",
    [
        (Ok(3), (StatusCode.UNSET, None, {})),
        (Error((*Fault.of(Reason.UNREADABLE, "input"), *Fault.of(Reason.FAILED, "stage"))), (StatusCode.ERROR, "input is unreadable", {"error.type": "UNREADABLE"})),
    ],
)
def test_a_span_takes_the_first_fault_of_its_work(tracing: TracerProvider, result: Outcome[int], expected: tuple[StatusCode, str | None, dict[str, str]]) -> None:
    """A failed result marks the span with its first fault, a success leaves it unset, and both come back as given."""
    with tracing.get_tracer("suite").start_as_current_span("work") as span:
        assert record_result(span, result) == result
    assert isinstance(span, ReadableSpan)
    assert (span.status.status_code, span.status.description, dict(span.attributes or {})) == expected
