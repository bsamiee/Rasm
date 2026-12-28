"""Lighting calculation failures."""

from enum import StrEnum

# --- [TYPES] ----------------------------------------------------------------------------


class LightingReason(StrEnum):
    """Lighting calculation failures."""

    OVERFLOW = "{subject} overflowed {member}"


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["LightingReason"]
