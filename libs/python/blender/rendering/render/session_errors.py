"""Render session failures."""

from enum import StrEnum

# --- [TYPES] ----------------------------------------------------------------------------


class SessionReason(StrEnum):
    """Render session failures."""

    INVALID_OCIO_CONFIG = "{subject} has invalid OpenColorIO configuration ({member})"


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SessionReason"]
