"""Status of a span from the result of the work it covers."""

from expression import Error
from opentelemetry.semconv.attributes.error_attributes import ERROR_TYPE
from opentelemetry.trace import Span, StatusCode

from rasm.records.faults import Outcome

# --- [OPERATIONS] -----------------------------------------------------------------------


def record_result[T](span: Span, result: Outcome[T], /) -> Outcome[T]:
    """Marks a span failed where its work failed.

    The first fault's message is the status description and the name of its reason `error.type`. A success leaves the status unset, as OpenTelemetry asks of instrumentation.

    Returns:
        The result as given.
    """
    match result:
        case Error((first, *_)):
            span.set_status(StatusCode.ERROR, first.message)
            span.set_attribute(ERROR_TYPE, first.reason.name)
        case _:
            pass
    return result


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["record_result"]
