"""Native bottom-up pixel buffers and top-down planes."""

from functools import partial
from math import prod

import bpy
from expression import Error, Ok
from expression.extra.result import catch
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import HostReason
from rasm.records.faults import Fault, Outcome, Reason


def pixel_shape(image: bpy.types.Image, /) -> Outcome[tuple[int, int, int]]:
    width, height = map(int, image.size)
    shape = (height, width, image.channels)
    match image.type:
        case "MULTILAYER":
            return Error(Fault.of(Reason.UNMET, image, member="single-layer image"))
        case _ if min(shape) <= 0:
            return Error(Fault.of(Reason.ABSENT, image, member=image.filepath))
        case _:
            return Ok(shape)


def copied_pixels(image: bpy.types.Image, buffer: NDArray[numpy.float32], /) -> Outcome[NDArray[numpy.float32]]:
    return catch(image.pixels.foreach_get, exception=TypeError)(buffer.reshape(-1)).map_error(partial(Fault.of, HostReason.REFUSED, image)).map(lambda _: buffer)


def read_pixels_into(image: bpy.types.Image, buf: NDArray[numpy.float32]) -> Outcome[NDArray[numpy.float32]]:
    """Copies pixels into a caller-owned contiguous float32 buffer with matching shape or element count."""

    def copied(shape: tuple[int, int, int], /) -> Outcome[NDArray[numpy.float32]]:
        match buf.dtype == numpy.float32 and buf.flags.c_contiguous, buf.shape:
            case True, current if current == shape or current == (prod(shape),):
                return copied_pixels(image, buf)
            case _:
                return Error(Fault.of(Reason.OUTSIDE, image, (buf.shape, buf.dtype), member=f"contiguous float32 buffer of shape {shape}"))

    return pixel_shape(image).bind(copied)


def pixels(image: bpy.types.Image) -> Outcome[NDArray[numpy.float32]]:
    """Reads float32 pixels bottom row first as `(height, width, channels)`, refusing `MULTILAYER` or empty buffers."""
    return pixel_shape(image).bind(lambda shape: copied_pixels(image, numpy.empty(shape, dtype=numpy.float32)))


def aspect(image: bpy.types.Image) -> Outcome[float]:
    """Returns the default image buffer's displayed width to height, absent fault without a buffer."""
    width, height = map(int, image.size)
    display = image.display_aspect
    return Ok(width * display.x / (height * display.y)) if width and height else Error(Fault.of(Reason.ABSENT, image, member=image.filepath))


def filled(image: bpy.types.Image, plane: NDArray[numpy.float32]) -> Outcome[None]:
    """Writes top-row-first associated float32 plane into image pixels, widening gray and padding channels."""
    width, height = map(int, image.size)
    channels = image.channels
    if plane.ndim != 3 or plane.shape[:2] != (height, width) or not 0 < plane.shape[2] <= channels:
        return Error(Fault.of(Reason.OUTSIDE, image, plane.shape, member="image pixel dimensions"))
    color = unassociated(plane[::-1]) if straight_alpha(image) else plane[::-1]
    if color.shape[2] == 1 and channels >= 3:
        color = numpy.broadcast_to(color, (height, width, 3))
    if (written := color.shape[2]) == channels:
        buffer = numpy.ascontiguousarray(color)
    else:
        buffer = numpy.zeros((height, width, channels), dtype=numpy.float32)
        buffer[..., :written] = color
        buffer[..., 3:4] = 1.0
    return catch(image.pixels.foreach_set, exception=TypeError)(buffer.reshape(-1)).map_error(partial(Fault.of, HostReason.REFUSED, image)).map(lambda _: image.update())


def unassociated(plane: NDArray[numpy.float32], /) -> NDArray[numpy.float32]:
    """Converts RGBA to straight alpha, clearing RGB wherever alpha is nonpositive."""
    match plane.shape[-1]:
        case 4:
            result = numpy.zeros_like(plane)
            alpha = plane[..., 3:4]
            result[..., 3:4] = alpha
            numpy.divide(plane[..., :3], alpha, out=result[..., :3], where=alpha > 0.0)
            return result
        case _:
            return plane


def straight_alpha(image: bpy.types.Image) -> bool:
    """Whether the image's byte buffer stores straight color under an alpha the host reads."""
    match image:
        case bpy.types.Image(is_float=False, channels=4, alpha_mode="STRAIGHT" | "PREMUL", colorspace_settings=bpy.types.ColorManagedInputColorspaceSettings(is_data=False)):
            return True
        case _:
            return False


# --- [EXPORTS] -------------------------------------------------------------------------

__all__ = ["aspect", "filled", "pixels", "read_pixels_into", "straight_alpha"]
