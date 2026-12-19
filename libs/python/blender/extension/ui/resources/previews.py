"""Preview pixels of one extension: packed 8-bit preview thumbnails, HDR RGBA16F textures, and reusable SDR RGBA8 icon textures."""

from collections import OrderedDict
from collections.abc import Callable, Generator, Hashable
from contextlib import closing, contextmanager
from functools import partial
from itertools import count, islice
from typing import Final, Self

import bpy
import bpy.utils.previews
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import gpu
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records.faults import Fault, Outcome

from ...data.lifecycle.registration import Resource
from ...errors import HostReason
from ..screens.areas import redrawn
from .theme import Checker, Metrics

# --- [TYPES] ----------------------------------------------------------------------------

type Texture[M] = tuple[gpu.types.GPUTexture, M]

# --- [MODELS] ---------------------------------------------------------------------------


class PreviewKey(msgspec.Struct, frozen=True, kw_only=True):
    """Key, tile side in pixels, and checker of a drawn tile."""

    key: Hashable
    side: int
    checker: Checker

    @classmethod
    def read(cls, key: Hashable, side: int | None = None) -> Self:
        """Returns request at the current checker, Blender's preview render size by default."""
        return cls(key=key, side=bpy.app.render_preview_size if side is None else side, checker=Metrics.read().checker())

    def checkered(self, plane: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
        """Composites top-first associated RGBA over the checker as opaque RGBA."""
        height, width, _ = plane.shape
        rows, columns = numpy.indices((height, width), sparse=True)
        cell = self.checker.cell
        ground = numpy.where(((rows // cell + columns // cell) % 2 == 0)[..., None], numpy.asarray(self.checker.primary[:3], numpy.float32), numpy.asarray(self.checker.secondary[:3], numpy.float32))
        return numpy.concatenate((plane[..., :3] + (1.0 - plane[..., 3:]) * ground, numpy.ones((height, width, 1), numpy.float32)), axis=-1)


# --- [SERVICES] -------------------------------------------------------------------------


class Previews:
    """Preview collection of one extension and the finished request per slot, pixelless requests included."""

    # --- [STATE]

    __slots__ = ("_serials", "collection", "held")

    def __init__(self, collection: bpy.utils.previews.ImagePreviewCollection) -> None:
        """Holds the collection with no finished request."""
        self.collection = collection
        self.held: dict[Hashable, tuple[Hashable, str | None]] = {}
        self._serials = count()

    @classmethod
    @contextmanager
    def opened(cls) -> Generator[Self]:
        """Holds a new preview collection, closed at scope exit.

        Yields:
            Previews over the open collection.
        """
        with closing(bpy.utils.previews.new()) as collection:
            yield cls(collection)

    # --- [READS]

    def get(self, slot: Hashable) -> Option[bpy.types.ImagePreview]:
        """Returns the slot's native preview, Nothing while it holds no pixels."""
        return option.of_optional(self.held.get(slot, (None, None))[1]).map(self.collection.__getitem__)

    def read(self, slot: Hashable, key: Hashable) -> Option[Option[bpy.types.ImagePreview]]:
        """Returns the finished request's preview or pixelless result, Nothing for an absent or stale request."""
        match self.held.get(slot):
            case finished, name if finished == key:
                return Some(option.of_optional(name).map(self.collection.__getitem__))
            case _:
                return NOTHING

    # --- [WRITES]

    def written(self, slot: Hashable, key: Hashable, plane: Option[NDArray[numpy.float32] | NDArray[numpy.uint8]], *, notify: Option[Callable[[], Outcome[None]]] = NOTHING) -> Outcome[Option[int]]:
        """Writes top-first RGBA into the slot's 8-bit packed `ImagePreview` buffers, or drops the slot for no pixels, then records the finished request."""
        match plane:
            case Some(pixels):
                rgba_u8: NDArray[numpy.uint8] = (
                    numpy.ascontiguousarray(pixels[::-1], dtype=numpy.uint8) if pixels.dtype == numpy.uint8 else numpy.rint(numpy.clip(pixels[::-1], 0.0, 1.0) * 255.0).astype(numpy.uint8)
                )
                name = self.held.get(slot, (None, None))[1]
                native_key = str(next(self._serials)) if name is None else name
                picture = self.collection.new(native_key) if name is None else self.collection[name]
                try:
                    filled_u8(picture, rgba_u8)
                except (RuntimeError, ValueError) as error:
                    if name is None:
                        del self.collection[native_key]
                    return Error(Fault.of(HostReason.REFUSED, slot, error))
                self.held[slot] = key, native_key
                return notify.map(lambda tell: tell()).default_with(lambda: redrawn().map(lambda _: None)).map(lambda _: Some(picture.icon_id))
            case _:
                name = self.held.get(slot, (None, None))[1]
                self.held[slot] = key, None
                return self._released(name, notify).map(lambda _: NOTHING)

    def dropped(self, slot: Hashable, *, notify: Option[Callable[[], Outcome[None]]] = NOTHING) -> Outcome[None]:
        """Clears slot and its finished request, calling `notify` (or redrawing) when a preview was removed."""
        return self._released(self.held.pop(slot, (None, None))[1], notify)

    def _released(self, name: str | None, notify: Option[Callable[[], Outcome[None]]], /) -> Outcome[None]:
        match name:
            case str():
                del self.collection[name]
                return notify.map(lambda tell: tell()).default_with(lambda: redrawn().map(lambda _: None))
            case _:
                return Ok(None)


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
        entry = option.of_optional(self.held.get(key))
        seq.iter(lambda _: self.held.move_to_end(key))(entry.to_list())
        return entry

    def stored(self, key: Hashable, plane: NDArray[numpy.float32], limit: int, kept: frozenset[Hashable], *, metadata: M) -> Outcome[Texture[M]]:
        """Uploads associated display colors into a fresh `RGBA16F` texture preserving >1.0 HDR values, evicting oldest unpinned textures past limit.

        Args:
            key: Content digest with color transfer, or render request key.
            plane: Top-first float32 RGBA with associated display colors.
            limit: Texture count past which eviction starts.
            kept: Keys open editors pin.
            metadata: Value retained and evicted with the texture.

        Returns:
            Uploaded `RGBA16F` texture and metadata, even when evicted, or GPU fault.
        """

        def published(texture: gpu.types.GPUTexture) -> Texture[M]:
            """Caches upload, evicting entries past limit."""
            entry = self.held[key] = texture, metadata
            self.held.move_to_end(key)
            victims = tuple(islice((held for held in self.held if held not in kept), max(0, len(self.held) - limit)))
            seq.iter(self.held.__delitem__)(victims)
            return entry

        return uploaded(plane).map(published)


# --- [OPERATIONS] -----------------------------------------------------------------------


def image_texture(image: bpy.types.Image, /) -> Option[gpu.types.GPUTexture]:
    """Returns Blender's shared GPU texture for a populated image."""
    match bpy.app.background, image.has_data:
        case False, True:
            try:
                held = gpu.texture.from_image(image)
            except (AttributeError, RuntimeError, ValueError):
                return NOTHING
            return Some(held).filter(lambda texture: texture.width > 0 and texture.height > 0)
        case _:
            return NOTHING


def ensure_gpu() -> Outcome[None]:
    """Initializes the headless GPU context ONLY in background mode; never calls `gpu.init()` in GUI mode."""
    return catch(gpu.init, exception=SystemError)().map_error(partial(Fault.of, HostReason.REFUSED, "gpu.init")) if bpy.app.background else Ok(None)


def filled_u8(preview: bpy.types.ImagePreview, rgba_u8: NDArray[numpy.uint8], /) -> None:
    """Writes bottom-first premultiplied RGBA into both native 8-bit preview buffers."""
    height, width, _ = rgba_u8.shape
    packed = numpy.ascontiguousarray(rgba_u8, dtype=numpy.uint8).view(numpy.int32).ravel()
    preview.image_size = preview.icon_size = width, height
    preview.image_pixels.foreach_set(packed)
    preview.icon_pixels.foreach_set(packed)


def uploaded(plane: NDArray[numpy.float32] | NDArray[numpy.uint8], /, *, existing: Option[gpu.types.GPUTexture] = NOTHING) -> Outcome[gpu.types.GPUTexture]:
    """Uploads top-first RGBA as RGBA8 or RGBA16F and can reuse a compatible texture."""
    pixels = numpy.ascontiguousarray(plane[::-1])
    height, width, _ = pixels.shape
    texture_format, component = ("RGBA8", "UBYTE") if pixels.dtype == numpy.uint8 else ("RGBA16F", "FLOAT")

    def allocate_or_update(_: None) -> Outcome[gpu.types.GPUTexture]:
        try:
            rgba = pixels.reshape(height, width, 4)
            buffer = gpu.types.Buffer(component, rgba.shape, memoryview(rgba))
            match existing:
                case Some(texture) if (texture.format, texture.width, texture.height) == (texture_format, width, height):
                    texture.update(buffer, format=component)
                    return Ok(texture)
                case _:
                    return Ok(gpu.types.GPUTexture((width, height), format=texture_format, data=buffer))
        except (RuntimeError, ValueError) as error:
            return Error(Fault.of(HostReason.REFUSED, gpu.types.GPUTexture, error))

    return ensure_gpu().bind(allocate_or_update)


# --- [COMPOSITION] ----------------------------------------------------------------------

PREVIEWS: Final = Resource[Previews](made=lambda _identity: Previews.opened())

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PREVIEWS", "PreviewKey", "Texture", "Textures", "ensure_gpu", "filled_u8", "image_texture", "uploaded"]
