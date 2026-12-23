"""Unsupported output settings."""

from enum import StrEnum

# --- [TYPES] ----------------------------------------------------------------------------


class OutputReason(StrEnum):
    """Unsupported output settings."""

    UNSUPPORTED_FORMAT = "{subject} does not support {member}"


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["OutputReason"]
