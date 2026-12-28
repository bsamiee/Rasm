"""Texture faults, refusals of the native material library and MaterialX graph errors."""

from enum import StrEnum
from typing import override

import msgspec

# --- [TYPES] ----------------------------------------------------------------------------


class TextureReason(StrEnum):
    """Refusals and losses of texture and material work, each value the report template of its fault."""

    APPROXIMATED = "{subject} holds {member} only approximately"
    BAKED = "{subject} keeps {member} as an image, so its settings no longer change it"
    OMITTED = "{subject} leaves out {member}"
    STALLED = "{subject} waits for a GPU command that never ended, and no other can start in this session"
    OUT_OF_MEMORY = "{subject} needs more memory than the device has free"
    UNSUPPORTED = "{subject} needs what this library or device does not offer"


class MaterialFailure(msgspec.Struct, frozen=True):
    """What the native library answered, as the cause of a fault, its operation, status code and the name of that status kept beside the message."""

    operation: str
    status: int
    category: str
    message: str

    @override
    def __str__(self) -> str:
        return self.message


class MaterialXError(ValueError):
    """MaterialX operation, operand or connection outside the supported graph."""


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MaterialFailure", "MaterialXError", "TextureReason"]
