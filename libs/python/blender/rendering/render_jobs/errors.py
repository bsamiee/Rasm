"""Worker failures."""

from enum import StrEnum

# --- [TYPES] ----------------------------------------------------------------------------


class JobReason(StrEnum):
    """Worker failures."""

    CANCELLED = "{subject} was cancelled"
    UNREACHABLE = "{subject} cannot reach {member}"


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["JobReason"]
