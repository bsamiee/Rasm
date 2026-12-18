"""Preview pixels of one extension: its preview collection and GPU preview textures."""

from collections import OrderedDict
from collections.abc import Generator, Hashable
from contextlib import closing, contextmanager
from functools import partial
from itertools import count, islice
from typing import Final, Self

import bpy
import bpy.utils.previews
from expression import NOTHING, Ok, Option, option, Some
from expression.collections import seq
from expression.extra.result import catch
import gpu
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records import Fault, Outcome

from ...data.lifecycle.registration import Resource
from ...errors import HostReason
from .._screens.areas import redrawn
from .theme import Checker, Metrics

# --- [TYPES] ----------------------------------------------------------------------------

type Texture[M] = tuple[gpu.types.GPUTexture, M]

# --- [CONSTANTS] ------------------------------------------------------------------------

_COMPONENT: Final = numpy.dtype(numpy.float16)

# --- [MODELS] ---------------------------------------------------------------------------


class _Slot(msgspec.Struct, frozen=True, kw_only=True):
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


class _Previews:
    """Preview collection of one extension and the finished request per slot, pixelless requests included."""

    # --- [STATE]

    __slots__ = ("_serials", "collection", "held")

    def __init__(self, collection: bpy.utils.previews.ImagePreviewCollection) -> None:
        """Holds the collection with no finished request."""
        self.collection = collection
        self.held: dict[Hashable, _Slot] = {}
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

    def written(self, slot: Hashable, key: Hashable, plane: Option[NDArray[numpy.float32]]) -> Outcome[Option[int]]:
        """Writes top-first RGBA into the slot's image and icon buffers at full size, or drops the slot for no pixels, then records the finished request."""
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
                filled(preview, numpy.ascontiguousarray(pixels[::-1]).reshape(-1), (width, height))
                self.held[slot] = _Slot(serial=Some(serial), finished=key)
                return redrawn().map(lambda _: Some(preview.icon_id))
            case _:
                dropped = self.dropped(slot)
                self.held[slot] = _Slot(serial=NOTHING, finished=key)
                return dropped.map(lambda _: NOTHING)

    def dropped(self, slot: Hashable) -> Outcome[None]:
        """Clears slot and its finished request, redrawing when a preview was removed."""
        match option.of_optional(self.held.pop(slot, None)).bind(lambda held: held.serial):
            case Some(serial):
                del self.collection[str(serial)]
                return redrawn().map(lambda _: None)
            case _:
                return Ok(None)


class Textures[M]:
    """Preview textures and their metadata, least recently shown first."""

    __slots__ = ("held",)

    def __init__(self) -> None:
        """Holds no texture."""
        self.held: OrderedDict[Hashable, Texture[M]] = OrderedDict()

    @property
    def memory(self) -> int:
        """Estimated base-level pixel bytes in the upload format."""
        return sum(texture.width * texture.height for texture, _ in self.held.values()) * 4 * _COMPONENT.itemsize

    def cleared(self) -> int:
        """Releases every held texture, answering how many it held."""
        count = len(self.held)
        self.held.clear()
        return count

    def shown(self, key: Hashable) -> Option[Texture[M]]:
        """Reads texture and metadata by key, marking them most recent."""
        entry = option.of_optional(self.held.get(key))
        seq.iter(lambda _: self.held.move_to_end(key))(entry.to_list())
        return entry

    def stored(self, key: Hashable, plane: NDArray[numpy.float32], limit: int, kept: frozenset[Hashable], *, metadata: M) -> Outcome[Texture[M]]:
        """Uploads associated display colors drawn under `ALPHA_PREMULT` blending, evicting oldest unpinned textures past limit.

        Args:
            key: Content digest with color transfer, or render request key.
            plane: Top-first RGBA with associated display colors.
            limit: Texture count past which eviction starts.
            kept: Keys open editors pin.
            metadata: Value retained and evicted with the texture.

        Returns:
            Uploaded texture and metadata, even when evicted, or GPU fault.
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


def filled(preview: bpy.types.ImagePreview, pixels: NDArray[numpy.float32], size: tuple[int, int] | bpy.types.bpy_prop_array) -> None:
    """Writes flat RGBA into a preview's image and icon buffers at one size."""
    preview.image_size = preview.icon_size = size
    preview.image_pixels_float.foreach_set(pixels)
    preview.icon_pixels_float.foreach_set(pixels)


def uploaded(plane: NDArray[numpy.float32]) -> Outcome[gpu.types.GPUTexture]:
    """Uploads top-first RGBA into a half-float RGBA texture with bottom-first rows."""
    pixels = numpy.ascontiguousarray(plane[::-1])
    return (
        catch(gpu.init, exception=SystemError)()
        .map_error(partial(Fault.of, HostReason.REFUSED, "gpu.init"))
        .bind(
            lambda _: catch(gpu.types.GPUTexture, exception=RuntimeError)(
                (pixels.shape[1], pixels.shape[0]), format="RGBA16F", data=gpu.types.Buffer("FLOAT", pixels.shape, memoryview(pixels))
            ).map_error(partial(Fault.of, HostReason.REFUSED, "gpu.types.GPUTexture"))
        )
    )


# --- [COMPOSITION] ----------------------------------------------------------------------

PREVIEWS: Final = Resource[_Previews](made=lambda _identity: _Previews.opened())

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PREVIEWS", "PreviewKey", "Texture", "Textures", "filled", "uploaded"]
