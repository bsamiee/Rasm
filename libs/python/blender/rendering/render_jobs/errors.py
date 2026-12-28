"""Worker failures."""

from enum import StrEnum

# --- [TYPES] ----------------------------------------------------------------------------


class JobReason(StrEnum):
    """Worker failures."""

    CANCELLED = "{subject} was cancelled"
    EXPIRED = "{subject} took longer than {member}"


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["JobReason"]
