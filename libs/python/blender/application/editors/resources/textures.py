"""Acquire native image textures and upload or cache preview pixels."""

from collections import OrderedDict
from collections.abc import Hashable
from functools import partial
from itertools import islice
from typing import Literal

import bpy.utils.previews
from expression import NOTHING, Ok, Option, Some
from expression.extra.result import catch
import gpu
import numpy
from numpy.typing import NDArray

from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.records.faults import Fault, Outcome

# --- [TYPES] ----------------------------------------------------------------------------

type Texture[M] = tuple[gpu.types.GPUTexture, M]


class Textures[M]:
    """HDR `RGBA16F` preview textures and their metadata, least recently shown first."""

    __slots__ = ("held",)

    def __init__(self) -> None:
        """Holds no texture."""
        self.held: OrderedDict[Hashable, Texture[M]] = OrderedDict()

    @property
    def memory(self) -> int:
        """Estimated base-level pixel bytes in the `RGBA16F` upload format."""
        return sum(texture.width * texture.height for texture, _ in self.held.values()) * 4 * numpy.dtype(numpy.float16).itemsize

    def cleared(self) -> int:
        """Releases every held texture, answering how many it held."""
        count_held = len(self.held)
        self.held.clear()
        return count_held

    def shown(self, key: Hashable) -> Option[Texture[M]]:
        """Reads texture and metadata by key, marking them most recent."""
        entry = self.held.get(key)
        if entry is None:
            return NOTHING
        self.held.move_to_end(key)
        return Some(entry)

    def stored(self, key: Hashable, plane: NDArray[numpy.float32], limit: int, kept: frozenset[Hashable], *, metadata: M) -> Outcome[Texture[M]]:
        """Upload premultiplied colors to an RGBA16F texture without clipping highlights, evicting the oldest unpinned textures as needed."""

        def published(texture: gpu.types.GPUTexture) -> Texture[M]:
            """Caches upload, evicting entries past limit."""
            entry = self.held[key] = texture, metadata
            self.held.move_to_end(key)
            victims = tuple(islice((held for held in self.held if held not in kept), max(0, len(self.held) - limit)))
            for victim in victims:
                del self.held[victim]
            return entry

        return uploaded(plane).map(published)


# --- [OPERATIONS] -----------------------------------------------------------------------


def image_texture(image: bpy.types.Image, /) -> Option[gpu.types.GPUTexture]:
    """Returns Blender's shared GPU texture for a populated image."""
    if bpy.app.background or not image.has_data:
        return NOTHING
    try:
        texture = gpu.texture.from_image(image)
    except (AttributeError, RuntimeError, ValueError):
        return NOTHING
    return Some(texture).filter(lambda held: held.width > 0 and held.height > 0)


def ensure_gpu() -> Outcome[None]:
    """Initializes the headless GPU context ONLY in background mode; never calls `gpu.init()` in GUI mode."""
    return catch(gpu.init, exception=SystemError)().map_error(partial(Fault.of, BlenderReason.REFUSED, "gpu.init")) if bpy.app.background else Ok(None)


def uploaded(
    plane: NDArray[numpy.float32] | NDArray[numpy.uint8], /, *, existing: Option[gpu.types.GPUTexture] = NOTHING, float_format: Literal["RGBA16F", "RGBA32F"] = "RGBA16F"
) -> Outcome[gpu.types.GPUTexture]:
    """Uploads top-first RGBA at the chosen float precision or reuses a compatible 2D byte texture."""

    def transfer() -> gpu.types.GPUTexture:
        height, width, _ = plane.shape
        size = width, height
        rgba = numpy.ascontiguousarray(plane[::-1]).reshape(height, width, 4)
        if rgba.dtype != numpy.uint8:
            return gpu.types.GPUTexture(size, format=float_format, data=gpu.types.Buffer("FLOAT", rgba.shape, memoryview(rgba)))

        data = gpu.types.Buffer("UBYTE", rgba.shape, memoryview(rgba))
        match existing:
            case Some(texture) if (texture.format, texture.width, texture.height) == ("RGBA8", *size) and catch(texture.update, exception=ValueError)(data).is_ok():
                return texture
            case _:
                texture = gpu.types.GPUTexture(size)
                texture.update(data)
                return texture

    return ensure_gpu().bind(lambda _: bpy_call(gpu.types.GPUTexture, transfer))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Texture", "Textures", "ensure_gpu", "image_texture", "uploaded"]
