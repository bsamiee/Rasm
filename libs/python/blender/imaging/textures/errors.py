"""Texture faults and MaterialX graph errors."""

from enum import StrEnum

# --- [TYPES] ----------------------------------------------------------------------------


class TextureReason(StrEnum):
    """Refusals of texture work, each value the report template of its fault."""

    STALLED = "{subject} waits for a GPU command that never ended, and no other can start in this session"


class MaterialXError(ValueError):
    """MaterialX operation, operand or connection outside the supported graph."""


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MaterialXError", "TextureReason"]
