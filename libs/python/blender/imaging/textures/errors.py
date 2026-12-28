"""Losses of texture and material work, and MaterialX graph errors."""

from enum import StrEnum

# --- [TYPES] ----------------------------------------------------------------------------


class TextureReason(StrEnum):
    """Losses of texture and material work, each value the report template of its fault."""

    APPROXIMATED = "{subject} holds {member} only approximately"
    BAKED = "{subject} keeps {member} as an image, so its settings no longer change it"
    OMITTED = "{subject} leaves out {member}"


class MaterialXError(ValueError):
    """MaterialX operation, operand or connection outside the supported graph."""


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MaterialXError", "TextureReason"]
