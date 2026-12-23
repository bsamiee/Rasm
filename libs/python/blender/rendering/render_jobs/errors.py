"""Queue ownership and worker failures."""

from enum import StrEnum

# --- [TYPES] ----------------------------------------------------------------------------


class JobReason(StrEnum):
    """Queue ownership and worker failures."""

    LOCKED = "{subject} is locked by another {member}"
    CANCELLED = "{subject} was cancelled ({member})"
    UNREACHABLE = "{subject} cannot reach {member}"


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["JobReason"]
