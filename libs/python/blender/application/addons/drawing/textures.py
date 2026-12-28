"""Image pixels on the GPU, uploaded or shared with Blender."""

from enum import auto, Flag
from functools import partial
from itertools import accumulate
from typing import Literal

import bpy
from expression import NOTHING, Ok, Option
from expression.extra.result import catch
import gpu
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.records.faults import Fault, Outcome

# --- [TYPES] ----------------------------------------------------------------------------


class TexelEncoding(Flag):
    """What the numbers in a texture stand for: colors ready for the display or plain data, linear light in Rec.709, or linear light in the file's own working space, each with its color multiplied by alpha unless alpha is straight."""

    DISPLAY = 0
    LINEAR_REC709 = auto()
    SCENE_LINEAR = auto()
    STRAIGHT_ALPHA = auto()


# --- [OPERATIONS] -----------------------------------------------------------------------


def image_texture(image: bpy.types.Image, /) -> Option[tuple[gpu.types.GPUTexture, TexelEncoding]]:
    """Returns the texture Blender draws an image from, loading it when nothing has yet, with the encoding of its texels, Nothing for an image Blender cannot load or a background run."""
    if bpy.app.background or not all(image.size):
        return NOTHING

    alpha, generated = image.alpha_mode, image.type == "UV_TEST"
    associated = (generated or alpha != "STRAIGHT") if image.is_float else (not generated and alpha == "PREMUL")
    match image.colorspace_settings.is_data, bpy.data.colorspace.working_space_interop_id:
        case True, _:
            encoding = TexelEncoding.DISPLAY
        case False, "lin_rec709_scene":
            encoding = TexelEncoding.LINEAR_REC709
        case _:
            encoding = TexelEncoding.SCENE_LINEAR
    return bpy_call(image, gpu.texture.from_image, image).to_option().map(lambda texture: (texture, encoding if associated else encoding | TexelEncoding.STRAIGHT_ALPHA))


def uploaded(
    plane: NDArray[numpy.float32] | NDArray[numpy.uint8], /, *, existing: gpu.types.GPUTexture | None = None, float_format: Literal["RGBA16F", "RGBA32F"] = "RGBA16F"
) -> Outcome[gpu.types.GPUTexture]:
    """Uploads rows of RGBA, or of single numbers as one channel of half floats, top row first. RGBA bytes go into `existing` when it has their size."""

    def transfer() -> gpu.types.GPUTexture:
        height, width = plane.shape[:2]
        size = width, height
        rows = numpy.ascontiguousarray(plane[::-1])
        if rows.dtype != numpy.uint8:
            return gpu.types.GPUTexture(size, format="R16F" if plane.ndim == 2 else float_format, data=gpu.types.Buffer("FLOAT", rows.shape, memoryview(rows)))

        data = gpu.types.Buffer("UBYTE", rows.shape, memoryview(rows))
        if existing is not None and (existing.format, existing.width, existing.height) == ("RGBA8", *size) and catch(existing.update, exception=ValueError)(data).is_ok():
            return existing
        texture = gpu.types.GPUTexture(size)
        texture.update(data)
        return texture

    return ensure_gpu().bind(lambda _: bpy_call(gpu.types.GPUTexture, transfer))


def repeating_texture(plane: NDArray[numpy.float32], /) -> Outcome[gpu.types.GPUTexture]:
    """Uploads rows of RGBA, top row first, to repeat to every side.

    Returns:
        Layers of one size, each averaged over twice the texels of the one before, up to the shorter side, as Blender makes an add-on's texture none of the smaller copies a far surface is read from.
    """

    def transfer() -> gpu.types.GPUTexture:
        height, width = plane.shape[:2]
        steps = (1 << level for level in range(max(1, min(height, width)).bit_length() - 1))
        layers = numpy.stack(tuple(accumulate(steps, _softened, initial=numpy.asarray(plane[::-1], numpy.float32))))
        texture = gpu.types.GPUTexture((width, height), layers=len(layers), format="RGBA16F", data=gpu.types.Buffer("FLOAT", layers.shape, memoryview(layers)))
        texture.extend_mode("REPEAT")
        texture.mipmap_mode(use_mipmap=False, use_filter=True)
        return texture

    return ensure_gpu().bind(lambda _: bpy_call(gpu.types.GPUTexture, transfer))


def _softened(held: NDArray[numpy.float32], step: int, /) -> NDArray[numpy.float32]:
    """Averages each texel with those a step below, to the left and both, round the edges."""
    beside = held + numpy.roll(held, step, axis=1)
    return (beside + numpy.roll(beside, step, axis=0)) / 4.0


def ensure_gpu() -> Outcome[None]:
    """Starts the GPU context a background run lacks. A windowed session has one."""
    return catch(gpu.init, exception=SystemError)().map_error(partial(Fault.of, BlenderReason.REFUSED, "gpu.init")) if bpy.app.background else Ok(None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["TexelEncoding", "ensure_gpu", "image_texture", "repeating_texture", "uploaded"]
