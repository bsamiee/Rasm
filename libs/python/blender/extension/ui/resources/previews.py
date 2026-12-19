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

from rasm.records.faults import Fault, Outcome, Reason

from ...data.lifecycle.registration import Resource
from ...errors import HostReason
from ..screens.areas import redrawn
from .theme import Checker, Metrics

# --- [TYPES] ----------------------------------------------------------------------------

type Texture[M] = tuple[gpu.types.GPUTexture, M]

# --- [CONSTANTS] ------------------------------------------------------------------------

COMPONENT: Final = numpy.dtype(numpy.float16)

# --- [MODELS] ---------------------------------------------------------------------------


class Slot(msgspec.Struct, frozen=True, kw_only=True):
    """Preview collection entry index and the request key it satisfies."""

    serial: Option[int]
    finished: Hashable


class PreviewKey(msgspec.Struct, frozen=True, kw_only=True):
    """Key, tile side in pixels, and checker of a drawn tile."""

    key: Hashable
    side: int
    checker: Checker

    @classmethod
    def read(cls, key: Hashable, side: int = bpy.app.render_preview_size) -> Self:
        """Returns request at the current checker, Blender's preview render size by default."""
        return cls(key=key, side=side, checker=Metrics.read().checker())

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
        self.held: dict[Hashable, Slot] = {}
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
        return option.of_optional(self.held.get(slot)).bind(lambda held: held.serial).map(lambda serial: self.collection[str(serial)])

    def read(self, slot: Hashable, key: Hashable) -> Option[Option[bpy.types.ImagePreview]]:
        """Returns the finished request's preview or pixelless result, Nothing for an absent or stale request."""
        return Some(held.serial.map(lambda serial: self.collection[str(serial)])) if (held := self.held.get(slot)) is not None and held.finished == key else NOTHING

    # --- [WRITES]

    def written(self, slot: Hashable, key: Hashable, plane: Option[NDArray[numpy.float32] | NDArray[numpy.uint8]], *, notify: Option[Callable[[], Outcome[None]]] = NOTHING) -> Outcome[Option[int]]:
        """Writes top-first RGBA into the slot's 8-bit packed `ImagePreview` buffers, or drops the slot for no pixels, then records the finished request."""
        notifier = notify.default_with(lambda: lambda: redrawn().map(lambda _: None))
        match plane:
            case Some(pixels):
                height, width, _ = pixels.shape
                serial, preview = (
                    option
                    .of_optional(self.held.get(slot))
                    .bind(lambda held: held.serial)
                    .map(lambda serial: (serial, self.collection[str(serial)]))
                    .default_with(lambda: ((serial := next(self._serials)), self.collection.new(str(serial))))
                )
                rgba_u8: NDArray[numpy.uint8] = (
                    numpy.ascontiguousarray(pixels[::-1], dtype=numpy.uint8) if pixels.dtype == numpy.uint8 else numpy.rint(numpy.clip(pixels[::-1], 0.0, 1.0) * 255.0).astype(numpy.uint8)
                )
                filled_u8(preview, rgba_u8, (width, height))
                self.held[slot] = Slot(serial=Some(serial), finished=key)
                return notifier().map(lambda _: Some(preview.icon_id))
            case _:
                dropped = self.dropped(slot, notify=notify)
                self.held[slot] = Slot(serial=NOTHING, finished=key)
                return dropped.map(lambda _: NOTHING)

    def dropped(self, slot: Hashable, *, notify: Option[Callable[[], Outcome[None]]] = NOTHING) -> Outcome[None]:
        """Clears slot and its finished request, calling `notify` (or redrawing) when a preview was removed."""
        notifier = notify.default_with(lambda: lambda: redrawn().map(lambda _: None))
        match option.of_optional(self.held.pop(slot, None)).bind(lambda held: held.serial):
            case Some(serial):
                del self.collection[str(serial)]
                return notifier()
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
        return sum(texture.width * texture.height for texture, _ in self.held.values()) * 4 * COMPONENT.itemsize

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


def filled(preview: bpy.types.ImagePreview, pixels: NDArray[numpy.float32], size: tuple[int, int] | bpy.types.bpy_prop_array) -> None:
    """Writes flat float32 RGBA into a preview's image and icon float buffers at one size."""
    preview.image_size = preview.icon_size = size
    preview.image_pixels_float.foreach_set(pixels)
    preview.icon_pixels_float.foreach_set(pixels)


def filled_u8(preview: bpy.types.ImagePreview, rgba_u8: NDArray[numpy.uint8], size: tuple[int, int] | bpy.types.bpy_prop_array) -> None:
    """Writes 8-bit RGBA into a preview's image and icon buffers via a packed `int32` view (`W * H` elements, 4x smaller than float buffers)."""
    packed = numpy.ascontiguousarray(rgba_u8, dtype=numpy.uint8).view(numpy.int32).ravel()
    preview.image_size = preview.icon_size = size
    preview.image_pixels.foreach_set(packed)
    preview.icon_pixels.foreach_set(packed)


def uploaded(plane: NDArray[numpy.float32]) -> Outcome[gpu.types.GPUTexture]:
    """Uploads top-first float32 RGBA into a newly created `RGBA16F` texture with bottom-first rows, preserving >1.0 HDR values."""
    pixels = numpy.ascontiguousarray(plane[::-1], dtype=numpy.float32)
    return ensure_gpu().bind(
        lambda _: catch(gpu.types.GPUTexture, exception=RuntimeError)((pixels.shape[1], pixels.shape[0]), format="RGBA16F", data=gpu.types.Buffer("FLOAT", pixels.shape, memoryview(pixels))).map_error(
            partial(Fault.of, HostReason.REFUSED, "gpu.types.GPUTexture")
        )
    )


def uploaded_icon(plane: NDArray[numpy.uint8], existing: Option[gpu.types.GPUTexture] = NOTHING) -> Outcome[gpu.types.GPUTexture]:
    """Uploads an 8-bit SDR UI icon into a 2D `RGBA8` texture, reusing `existing` in-place via `GPUTexture.update(..., format='UBYTE')` when dimensions match."""
    if plane.ndim != 3 or plane.shape[2] != 4 or plane.shape[0] < 1 or plane.shape[1] < 1 or plane.dtype != numpy.uint8:
        return Error(Fault.of(Reason.INVALID, "SDR icon plane", plane.shape, member="non-empty (H, W, 4) uint8 RGBA"))
    pixels = numpy.ascontiguousarray(plane[::-1], dtype=numpy.uint8)
    height, width = pixels.shape[0], pixels.shape[1]
    buffer = gpu.types.Buffer("UBYTE", pixels.shape, memoryview(pixels))

    def allocate_or_update(_: None) -> Outcome[gpu.types.GPUTexture]:
        match existing:
            case Some(texture) if texture.format == "RGBA8" and texture.width == width and texture.height == height:
                try:
                    texture.update(buffer, format="UBYTE")
                except (RuntimeError, ValueError) as error:
                    return Error(Fault.of(HostReason.REFUSED, "gpu.types.GPUTexture.update", error))
                return Ok(texture)
            case _:
                return catch(gpu.types.GPUTexture, exception=RuntimeError)((width, height), format="RGBA8", data=buffer).map_error(partial(Fault.of, HostReason.REFUSED, "gpu.types.GPUTexture"))

    return ensure_gpu().bind(allocate_or_update)


# --- [COMPOSITION] ----------------------------------------------------------------------

PREVIEWS: Final = Resource[Previews](made=lambda _identity: Previews.opened())

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PREVIEWS", "PreviewKey", "Texture", "Textures", "ensure_gpu", "filled", "filled_u8", "image_texture", "uploaded", "uploaded_icon"]
