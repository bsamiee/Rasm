"""Status of a span from the faults of the work it covers."""

from opentelemetry.semconv.attributes.error_attributes import ERROR_TYPE
from opentelemetry.trace import Span, StatusCode

from rasm.records.faults import Faults

# --- [OPERATIONS] -----------------------------------------------------------------------


def record_faults(span: Span, faults: Faults, /) -> Faults:
    """Marks a span failed by the first fault of its work, as `outcome.map_error(partial(record_faults, span))` does for an outcome.

    The fault's message is the status description and the name of its reason `error.type`. Work that succeeded leaves the status unset, as OpenTelemetry asks of instrumentation.

    Returns:
        The faults as given.
    """
    span.set_status(StatusCode.ERROR, faults[0].message)
    span.set_attribute(ERROR_TYPE, faults[0].reason.name)
    return faults


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["record_faults"]
