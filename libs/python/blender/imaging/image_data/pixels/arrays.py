"""Transfer between native bottom-up buffers and top-down planes."""

from math import prod

import bpy
from expression import Error, Ok
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import bpy_call
from rasm.image_data.sources.tags import is_data
from rasm.rasters.files.buffers import rgba
from rasm.records.faults import Fault, Outcome, Reason

# --- [OPERATIONS] -----------------------------------------------------------------------


def read_pixels_into(image: bpy.types.Image, buf: NDArray[numpy.float32]) -> Outcome[NDArray[numpy.float32]]:
    """Copies bottom-up pixels into a writable contiguous plane or flat buffer."""

    def copied(shape: tuple[int, int, int], /) -> Outcome[NDArray[numpy.float32]]:
        return (
            _copied(image, buf)
            if buf.dtype == numpy.float32 and buf.flags.c_contiguous and buf.flags.writeable and buf.shape in {shape, (prod(shape),)}
            else Error(Fault.of(Reason.OUTSIDE, image, (buf.shape, buf.dtype), member=shape))
        )

    return _shape(image).bind(copied)


def _shape(image: bpy.types.Image, /) -> Outcome[tuple[int, int, int]]:
    width, height = image.size[0], image.size[1]
    match image.type, width, height:
        case "MULTILAYER", _, _:
            return Error(Fault.of(Reason.UNMET, image, member="single-layer image"))
        case (_, 0, _) | (_, _, 0):
            return Error(Fault.of(Reason.ABSENT, image, member=image.filepath))
        case _:
            return Ok((height, width, image.channels))


def _copied(image: bpy.types.Image, buffer: NDArray[numpy.float32], /) -> Outcome[NDArray[numpy.float32]]:
    return bpy_call(image, image.pixels.foreach_get, buffer.reshape(-1)).map(lambda _: buffer)


def pixels(image: bpy.types.Image) -> Outcome[NDArray[numpy.float32]]:
    """Copies the default single-layer buffer bottom row first."""
    return _shape(image).bind(lambda shape: _copied(image, numpy.empty(shape, dtype=numpy.float32)))


def aspect(image: bpy.types.Image) -> Outcome[float]:
    """Returns display width over height including pixel aspect."""
    width, height = image.size[0], image.size[1]
    display = image.display_aspect
    return Ok(width * display.x / (height * display.y)) if width and height else Error(Fault.of(Reason.ABSENT, image, member=image.filepath))


def filled(image: bpy.types.Image, plane: NDArray[numpy.float32], *, alpha_channel: int | None = None) -> Outcome[None]:
    """Writes a top-down associated plane with an optional explicit alpha index."""

    def copied(shape: tuple[int, int, int], /) -> Outcome[None]:
        channels = shape[-1]
        if plane.ndim != 3 or plane.shape[:2] != shape[:2] or not 0 < plane.shape[-1] <= channels or (alpha_channel is not None and (channels != 4 or not 0 <= alpha_channel < plane.shape[-1])):
            return Error(Fault.of(Reason.OUTSIDE, image, (plane.shape, alpha_channel), member=shape))
        source = plane[::-1]
        if alpha_channel is not None or source.shape[-1] < channels:
            source = rgba(source, alpha_channel=alpha_channel)[..., :channels] if channels >= 3 else numpy.pad(source, ((0, 0), (0, 0), (0, channels - source.shape[-1])))
        buffer = _unassociated(source) if straight_alpha(image) else numpy.ascontiguousarray(source, dtype=numpy.float32)
        return bpy_call(image, image.pixels.foreach_set, memoryview(buffer.reshape(-1))).bind(lambda _: bpy_call(image, image.update))

    return _shape(image).bind(copied)


def _unassociated(plane: NDArray[numpy.float32], /) -> NDArray[numpy.float32]:
    result = numpy.zeros(plane.shape, dtype=numpy.float32)
    alpha = plane[..., 3:4]
    result[..., 3:4] = alpha
    numpy.divide(plane[..., :3], alpha, out=result[..., :3], where=alpha > 0.0)
    return result


def straight_alpha(image: bpy.types.Image) -> bool:
    """Whether the native byte buffer stores unassociated color and opacity."""
    return not image.is_float and image.channels == 4 and image.alpha_mode in {"STRAIGHT", "PREMUL"} and not is_data(image.colorspace_settings)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["aspect", "filled", "pixels", "read_pixels_into", "straight_alpha"]
