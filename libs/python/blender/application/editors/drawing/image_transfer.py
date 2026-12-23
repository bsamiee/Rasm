"""Select the framebuffer transfer for color and data images."""

from enum import auto, Enum

import bpy

# --- [TYPES] ----------------------------------------------------------------------------


class ColorTransfer(Enum):
    """Explicit color transfer applied when drawing an image or texture onto the active framebuffer."""

    RAW = auto()
    LINEAR_TO_SRGB = auto()
    CUSTOM_OCIO = auto()


# --- [OPERATIONS] -----------------------------------------------------------------------


def image_transfer(image: bpy.types.Image, /) -> ColorTransfer:
    """Derives the GPU image transfer from its data role and the file's working-space interop ID."""
    match image.colorspace_settings.is_data, bpy.data.colorspace.working_space_interop_id:
        case True, _:
            return ColorTransfer.RAW
        case False, "lin_rec709_scene":
            return ColorTransfer.LINEAR_TO_SRGB
        case _:
            return ColorTransfer.CUSTOM_OCIO


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ColorTransfer", "image_transfer"]
