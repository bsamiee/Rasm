"""Image pixels on the GPU, uploaded, shared with Blender, or kept by key."""

from collections import OrderedDict
from collections.abc import Hashable, Mapping
from enum import auto, Flag
from functools import partial
from itertools import islice
from types import MappingProxyType
from typing import Final, Literal

import bpy
from expression import NOTHING, Ok, Option, Some
from expression.extra.result import catch
import gpu
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.records.faults import Fault, Outcome

# --- [VALUES] ---------------------------------------------------------------------------

_CHANNELS: Final[Mapping[str, int]] = MappingProxyType({"RGBA16F": 4, "R16F": 1})

# --- [TYPES] ----------------------------------------------------------------------------


class TexelEncoding(Flag):
    """What the numbers in a texture stand for: colors ready for the display or plain data, linear light in Rec.709, or linear light in the file's own working space, each with its color multiplied by alpha unless alpha is straight."""

    DISPLAY = 0
    LINEAR_REC709 = auto()
    SCENE_LINEAR = auto()
    STRAIGHT_ALPHA = auto()


class TextureCache[M]:
    """Half-float textures by key with a value kept beside each, dropping those shown longest ago."""

    __slots__ = ("held",)

    def __init__(self) -> None:
        """Holds no texture."""
        self.held: OrderedDict[Hashable, tuple[gpu.types.GPUTexture, M]] = OrderedDict()

    @property
    def memory(self) -> int:
        """Bytes the held pixels take, mip levels left out."""
        return sum(texture.width * texture.height * _CHANNELS[texture.format] for texture, _ in self.held.values()) * numpy.dtype(numpy.float16).itemsize

    def shown(self, key: Hashable) -> Option[tuple[gpu.types.GPUTexture, M]]:
        """Returns the texture of a key and marks it most recent."""
        entry = self.held.get(key)
        if entry is None:
            return NOTHING
        self.held.move_to_end(key)
        return Some(entry)

    def stored(self, key: Hashable, plane: NDArray[numpy.float32], limit: int, kept: frozenset[Hashable], *, metadata: M) -> Outcome[tuple[gpu.types.GPUTexture, M]]:
        """Uploads rows of RGBA or of single numbers, highlights above 1 included, then drops the oldest textures past `limit` that `kept` leaves out."""

        def published(texture: gpu.types.GPUTexture) -> tuple[gpu.types.GPUTexture, M]:
            entry = self.held[key] = texture, metadata
            self.held.move_to_end(key)
            for victim in tuple(islice((held for held in self.held if held not in kept), max(0, len(self.held) - limit))):
                del self.held[victim]
            return entry

        return uploaded(plane).map(published)

    def cleared(self) -> int:
        """Drops every texture and returns how many it held."""
        count = len(self.held)
        self.held.clear()
        return count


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


def ensure_gpu() -> Outcome[None]:
    """Starts the GPU context a background run lacks. A windowed session has one."""
    return catch(gpu.init, exception=SystemError)().map_error(partial(Fault.of, BlenderReason.REFUSED, "gpu.init")) if bpy.app.background else Ok(None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["TexelEncoding", "TextureCache", "ensure_gpu", "image_texture", "uploaded"]
