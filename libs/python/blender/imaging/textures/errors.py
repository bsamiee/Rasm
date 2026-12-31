"""Losses of texture and material work, and MaterialX graph errors."""

from enum import StrEnum
from typing import override

# --- [TYPES] ----------------------------------------------------------------------------


class TextureReason(StrEnum):
    """Losses of texture and material work, and files a failed delivery left in place, each value the report template of its fault."""

    APPROXIMATED = "{subject} holds {member} only approximately"
    BAKED = "{subject} keeps {member} as an image, so its settings no longer change it"
    OMITTED = "{subject} leaves out {member}"
    PUBLISHED = "{subject} was written before the rest failed"


class MaterialXError(ValueError):
    """MaterialX operation, operand or connection outside the supported graph, named from the place to the cause."""

    @override
    def __str__(self) -> str:
        return ". ".join(map(str, self.args))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MaterialXError", "TextureReason"]
