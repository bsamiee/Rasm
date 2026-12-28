"""Own Blender preview collection entries and their update callbacks."""

from collections.abc import Callable, Generator, Hashable
from contextlib import closing, contextmanager
from itertools import count
from typing import Final, Self

import bpy.utils.previews
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec
import numpy
from numpy.typing import NDArray
from rasm.editors.resources.theme import Checker, Metrics
from rasm.editors.screens.regions import redrawn

from rasm.addons.registration.resources import Resource
from rasm.datablocks.errors import BlenderReason
from rasm.records.faults import Fault, Outcome

# --- [TYPES] ----------------------------------------------------------------------------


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
        primary, secondary, cell = self.checker.primary, self.checker.secondary, self.checker.cell
        output = numpy.empty_like(plane)
        rgb, alpha = output[..., :3], output[..., 3:]
        rgb[...] = primary[:3]
        alternate = numpy.logical_xor((rows // cell) % 2, (columns // cell) % 2)
        numpy.copyto(rgb, numpy.asarray(secondary[:3], dtype=numpy.float32), where=alternate[..., None])
        numpy.subtract(1.0, plane[..., 3:], out=alpha)
        numpy.multiply(rgb, alpha, out=rgb)
        numpy.add(plane[..., :3], rgb, out=rgb)
        alpha.fill(1.0)
        return output


class Previews:
    """Preview collection of one extension and the finished request per slot, pixelless requests included."""

    __slots__ = ("_serials", "collection", "held")

    def __init__(self, collection: bpy.utils.previews.ImagePreviewCollection) -> None:
        """Holds the collection with no finished request."""
        self.collection = collection
        self.held: dict[Hashable, tuple[Hashable, str | None]] = {}
        self._serials = count()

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
        name = self.held.get(slot, (None, None))[1]
        if not isinstance(plane, Some):
            self.held[slot] = key, None
            return self._released(name, notify).map(lambda _: NOTHING)

        pixels = plane.value[::-1]
        rgba_u8 = numpy.ascontiguousarray(pixels, dtype=numpy.uint8) if pixels.dtype == numpy.uint8 else numpy.rint(numpy.clip(pixels, 0.0, 1.0) * 255.0).astype(numpy.uint8)
        native_key = str(next(self._serials)) if name is None else name
        picture = self.collection.new(native_key) if name is None else self.collection[native_key]
        try:
            filled_u8(picture, rgba_u8)
        except (RuntimeError, ValueError) as error:
            if name is None:
                del self.collection[native_key]
            return Error(Fault.of(BlenderReason.REFUSED, slot, error))
        self.held[slot] = key, native_key
        return _notify(notify).map(lambda _: Some(picture.icon_id))

    def dropped(self, slot: Hashable, *, notify: Option[Callable[[], Outcome[None]]] = NOTHING) -> Outcome[None]:
        """Clears slot and its finished request, calling `notify` (or redrawing) when a preview was removed."""
        return self._released(self.held.pop(slot, (None, None))[1], notify)

    def _released(self, name: str | None, notify: Option[Callable[[], Outcome[None]]], /) -> Outcome[None]:
        match name:
            case str():
                del self.collection[name]
                return _notify(notify)
            case _:
                return Ok(None)


# --- [OPERATIONS] -----------------------------------------------------------------------


def filled_u8(preview: bpy.types.ImagePreview, rgba_u8: NDArray[numpy.uint8], /) -> None:
    """Writes bottom-first premultiplied RGBA into both native 8-bit preview buffers."""
    height, width, _ = rgba_u8.shape
    packed = numpy.ascontiguousarray(rgba_u8, dtype=numpy.uint8).reshape(height, width, 4).view(numpy.int32).ravel()
    preview.image_size = preview.icon_size = width, height
    preview.image_pixels.foreach_set(memoryview(packed))
    preview.icon_pixels.foreach_set(memoryview(packed))


def _notify(callback: Option[Callable[[], Outcome[None]]], /) -> Outcome[None]:
    return callback.map(lambda tell: tell()).default_with(lambda: redrawn().map(lambda _: None))


@contextmanager
def _previews(_identity: object, /) -> Generator[Previews]:
    with closing(bpy.utils.previews.new()) as collection:
        yield Previews(collection)


# --- [COMPOSITION] ----------------------------------------------------------------------

PREVIEWS: Final = Resource(made=_previews)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PREVIEWS", "PreviewKey", "filled_u8"]
