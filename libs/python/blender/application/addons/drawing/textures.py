"""Image pixels on the GPU, uploaded, shared with Blender, or kept by key."""

from collections import OrderedDict
from collections.abc import Hashable
from enum import auto, Enum
from functools import partial
from itertools import islice
from typing import Literal

import bpy
from expression import NOTHING, Ok, Option, Some
from expression.extra.result import catch
import gpu
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.records.faults import Fault, Outcome

# --- [TYPES] ----------------------------------------------------------------------------


class TexelEncoding(Enum):
    """What the numbers in a texture stand for: colors ready for the display or plain data, linear light in Rec.709, or linear light in the file's own working space."""

    DISPLAY = auto()
    LINEAR_REC709 = auto()
    SCENE_LINEAR = auto()


class TextureCache[M]:
    """Half-float textures by key with a value kept beside each, dropping those shown longest ago."""

    __slots__ = ("held",)

    def __init__(self) -> None:
        """Holds no texture."""
        self.held: OrderedDict[Hashable, tuple[gpu.types.GPUTexture, M]] = OrderedDict()

    @property
    def memory(self) -> int:
        """Bytes the held pixels take, mip levels left out."""
        return sum(texture.width * texture.height for texture, _ in self.held.values()) * 4 * numpy.dtype(numpy.float16).itemsize

    def shown(self, key: Hashable) -> Option[tuple[gpu.types.GPUTexture, M]]:
        """Returns the texture of a key and marks it most recent."""
        entry = self.held.get(key)
        if entry is None:
            return NOTHING
        self.held.move_to_end(key)
        return Some(entry)

    def stored(self, key: Hashable, plane: NDArray[numpy.float32], limit: int, kept: frozenset[Hashable], *, metadata: M) -> Outcome[tuple[gpu.types.GPUTexture, M]]:
        """Uploads RGBA rows, highlights above 1 included, then drops the oldest textures past `limit` that `kept` leaves out."""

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
    """Returns the texture Blender draws an image from, with the encoding of its texels, Nothing for an image without pixels or a background run."""
    if bpy.app.background or not image.has_data:
        return NOTHING
    try:
        texture = gpu.texture.from_image(image)
    except (AttributeError, RuntimeError, ValueError):
        return NOTHING
    match image.colorspace_settings.is_data, bpy.data.colorspace.working_space_interop_id:
        case True, _:
            encoding = TexelEncoding.DISPLAY
        case False, "lin_rec709_scene":
            encoding = TexelEncoding.LINEAR_REC709
        case _:
            encoding = TexelEncoding.SCENE_LINEAR
    return Some((texture, encoding)).filter(lambda held: held[0].width > 0 and held[0].height > 0)


def uploaded(
    plane: NDArray[numpy.float32] | NDArray[numpy.uint8], /, *, existing: gpu.types.GPUTexture | None = None, float_format: Literal["RGBA16F", "RGBA32F"] = "RGBA16F"
) -> Outcome[gpu.types.GPUTexture]:
    """Uploads RGBA rows, top row first. Bytes go into `existing` when it has their size."""

    def transfer() -> gpu.types.GPUTexture:
        height, width, _ = plane.shape
        size = width, height
        rgba = numpy.ascontiguousarray(plane[::-1]).reshape(height, width, 4)
        if rgba.dtype != numpy.uint8:
            return gpu.types.GPUTexture(size, format=float_format, data=gpu.types.Buffer("FLOAT", rgba.shape, memoryview(rgba)))

        data = gpu.types.Buffer("UBYTE", rgba.shape, memoryview(rgba))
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
