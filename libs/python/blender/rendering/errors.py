"""Render domain refusal reasons expressed as `Fault.filled` report templates."""

from enum import StrEnum

# --- [TYPES] ----------------------------------------------------------------------------


class RenderReason(StrEnum):
    """Refusal kinds specific to render outputs, lighting rigs, batch leases, and supervision."""

    LOCKED = "{subject} is locked"
    CANCELLED = "{subject} was cancelled"
    STALE = "{subject} is stale"
    UNREACHABLE = "{subject} is unreachable"
    EXHAUSTED = "{subject} exhausted {member}"
    OVERFLOW = "{subject} overflowed {member}"
    UNSUPPORTED_FORMAT = "{subject} does not support {member}"
    INVALID_OCIO_CONFIG = "{subject} has invalid OpenColorIO configuration ({member})"


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RenderReason"]
