"""What a render refuses."""

from enum import StrEnum

# --- [TYPES] ----------------------------------------------------------------------------


class RenderReason(StrEnum):
    """Causes a render refuses beside those of Blender and of a record."""

    UNSUPPORTED_FORMAT = "{subject} does not support {member}"
    INVALID_OCIO_CONFIG = "{subject} has invalid OpenColorIO configuration ({member})"


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RenderReason"]
