"""Pixels of an image as arrays, rows top first."""

from collections.abc import Buffer
from contextlib import AbstractContextManager, ExitStack
from functools import partial
from math import prod
import os
from pathlib import Path

import bpy
from expression import Error, Ok
import imbuf
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.image_data.settings import is_data
from rasm.rasters.files.buffers import rgba, unassociated
from rasm.records.faults import Fault, Outcome, Reason

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [IMAGES]


def read_pixels(image: bpy.types.Image, /, *, out: NDArray[numpy.float32] | None = None) -> Outcome[NDArray[numpy.float32]]:
    """Copies a single-layer image as height, width and channels, in the encoding and alpha Blender holds.

    `out` is contiguous storage for as many values, for a repeated read. The answer is then a view over it.

    Returns:
        Ok(pixels), an `ABSENT` fault for an image without any, `UNMET` for a multilayer one, or `OUTSIDE` for storage of another size.
    """

    def copied(shape: tuple[int, int, int], /) -> Outcome[NDArray[numpy.float32]]:
        storage = numpy.empty(shape, dtype=numpy.float32) if out is None else out
        if storage.dtype != numpy.float32 or not storage.flags.c_contiguous or not storage.flags.writeable or storage.shape not in {shape, (prod(shape),)}:
            return Error(Fault.of(Reason.OUTSIDE, image, (storage.shape, storage.dtype), member=shape))
        return bpy_call(image, image.pixels.foreach_get, storage.reshape(-1)).map(lambda _: storage.reshape(shape)[::-1])

    return _shape(image).bind(copied)


def write_pixels(image: bpy.types.Image, pixels: NDArray[numpy.float32], /, *, alpha_channel: int | None = None) -> Outcome[None]:
    """Fills an image of the same size with associated color, dividing alpha out again where it stores bytes.

    Args:
        image: Image to fill.
        pixels: Rows top first. One channel fills all three colors, and without alpha the image is opaque.
        alpha_channel: Channel holding alpha where it is not the fourth.

    Returns:
        Ok(None), or an `OUTSIDE` fault for pixels of another size or more channels than the image.
    """

    def filled(shape: tuple[int, int, int], /) -> Outcome[None]:
        channels = shape[-1]
        if pixels.ndim != 3 or pixels.shape[:2] != shape[:2] or not 0 < pixels.shape[-1] <= channels or (alpha_channel is not None and (channels != 4 or not 0 <= alpha_channel < pixels.shape[-1])):
            return Error(Fault.of(Reason.OUTSIDE, image, (pixels.shape, alpha_channel), member=shape))
        source = pixels[::-1]
        if alpha_channel is not None or source.shape[-1] < channels:
            source = rgba(source, alpha_channel=alpha_channel)[..., :channels] if channels >= 3 else numpy.pad(source, ((0, 0), (0, 0), (0, channels - source.shape[-1])))
        buffer = unassociated(source) if straight_alpha(image) else numpy.ascontiguousarray(source, dtype=numpy.float32)
        return bpy_call(image, image.pixels.foreach_set, memoryview(buffer.reshape(-1))).bind(lambda _: bpy_call(image, image.update))

    return _shape(image).bind(filled)


def _shape(image: bpy.types.Image, /) -> Outcome[tuple[int, int, int]]:
    width, height = image.size[0], image.size[1]
    match image.type, width, height:
        case "MULTILAYER", _, _:
            return Error(Fault.of(Reason.UNMET, image, member="single-layer image"))
        case (_, 0, _) | (_, _, 0):
            return Error(Fault.of(Reason.ABSENT, image, member=image.filepath))
        case _:
            return Ok((height, width, image.channels))


def display_aspect(image: bpy.types.Image, /) -> Outcome[float]:
    """Returns width over height as shown, by the size of the image and of its pixels."""
    width, height = image.size[0], image.size[1]
    pixel = image.display_aspect
    return Ok(width * pixel.x / (height * pixel.y)) if width and height else Error(Fault.of(Reason.ABSENT, image, member=image.filepath))


def straight_alpha(image: bpy.types.Image, /) -> bool:
    """Whether the buffer holds color apart from its alpha, as every byte buffer of color does."""
    return not image.is_float and image.channels == 4 and image.alpha_mode in {"STRAIGHT", "PREMUL"} and not is_data(image.colorspace_settings)


# --- [FILES]


def decode_pixels(source: Path | Buffer, /, *, region: tuple[tuple[int, int], tuple[int, int]] | None = None) -> Outcome[NDArray[numpy.float32]]:
    """Decodes a file, or the bytes of one, with Blender's own readers and without an image data-block.

    `region` holds its lowest and highest corner in pixels, counted from the lower left.

    Returns:
        Float pixels in the file's encoding, or a fault for a relative or missing path or a format Blender does not read.
    """
    match source:
        case Path() if not source.is_absolute():
            return Error(Fault.of(Reason.INVALID, source, member="absolute image path"))
        case Path() if not source.is_file():
            return Error(Fault.of(Reason.ABSENT, source.parent, member=source.name))
        case Path():
            decode = partial(imbuf.load, os.fspath(source))
        case _:
            decode = partial(imbuf.load_from_buffer, source)
    try:
        with ExitStack() as lifetime:
            held = decode()
            lifetime.callback(held.free)
            held.convert_buffer_type("FLOAT")
            match held.with_buffer(region=region):
                case AbstractContextManager() as access:
                    return Ok(numpy.array(lifetime.enter_context(access), dtype=numpy.float32, copy=True)[::-1])
                case refused:
                    return Error(Fault.of(BlenderReason.REFUSED, source, refused))
    except (BufferError, OSError, RuntimeError, TypeError, ValueError) as error:
        return Error(Fault.of(BlenderReason.REFUSED, source, error))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["decode_pixels", "display_aspect", "read_pixels", "write_pixels"]
