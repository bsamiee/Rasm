"""Pictures an extension draws in panels and menus, as Blender preview icons."""

from collections.abc import Callable, Generator, Hashable
from contextlib import closing, contextmanager
from itertools import count
from typing import Final, Self

import bpy.utils.previews
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.registration.resources import Resource
from rasm.datablocks.errors import BlenderReason
from rasm.editors.screens.areas import AreaQuery
from rasm.editors.theme import Checker, Metrics
from rasm.records.faults import Fault, Outcome

# --- [TYPES] ----------------------------------------------------------------------------


class PreviewKey(msgspec.Struct, frozen=True, kw_only=True):
    """What a picture shows, its side in pixels, and the transparency checker it is drawn over."""

    key: Hashable
    side: int
    checker: Checker

    @classmethod
    def read(cls, key: Hashable, side: int | None = None) -> Self:
        """Returns the key under the user's checker, at Blender's preview render size by default."""
        return cls(key=key, side=bpy.app.render_preview_size if side is None else side, checker=Metrics.read().checker())

    def checkered(self, plane: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
        """Returns premultiplied RGBA rows, top row first, laid over the checker and opaque."""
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
    """One extension's preview icons by slot, each with the key it was last written for, a slot written without pixels included."""

    __slots__ = ("_serials", "collection", "held")

    def __init__(self, collection: bpy.utils.previews.ImagePreviewCollection) -> None:
        """Holds no icon yet."""
        self.collection = collection
        self.held: dict[Hashable, tuple[Hashable, str | None]] = {}
        self._serials = count()

    # --- [READS]

    def get(self, slot: Hashable) -> Option[bpy.types.ImagePreview]:
        """Returns the slot's icon whatever key it was written for, Nothing while it holds no pixels."""
        return option.of_optional(self.held.get(slot, (None, None))[1]).map(self.collection.__getitem__)

    def read(self, slot: Hashable, key: Hashable) -> Option[Option[bpy.types.ImagePreview]]:
        """Returns what the slot was written with for this key, an icon or no pixels, Nothing when it was written for another key or never."""
        match self.held.get(slot):
            case finished, name if finished == key:
                return Some(option.of_optional(name).map(self.collection.__getitem__))
            case _:
                return NOTHING

    # --- [WRITES]

    def written(self, slot: Hashable, key: Hashable, plane: Option[NDArray[numpy.float32] | NDArray[numpy.uint8]], *, notify: Callable[[], Outcome[None]] | None = None) -> Outcome[Option[int]]:
        """Writes premultiplied RGBA rows, top row first, or drops the icon for no pixels, then calls `notify`, which redraws every editor by default."""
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

    def dropped(self, slot: Hashable, *, notify: Callable[[], Outcome[None]] | None = None) -> Outcome[None]:
        """Forgets a slot, and calls `notify` when it held an icon."""
        return self._released(self.held.pop(slot, (None, None))[1], notify)

    def _released(self, name: str | None, notify: Callable[[], Outcome[None]] | None, /) -> Outcome[None]:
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


def _notify(callback: Callable[[], Outcome[None]] | None, /) -> Outcome[None]:
    if callback is not None:
        return callback()
    AreaQuery().redraw()
    return Ok(None)


@contextmanager
def _previews(_identity: object, /) -> Generator[Previews]:
    with closing(bpy.utils.previews.new()) as collection:
        yield Previews(collection)


# --- [COMPOSITION] ----------------------------------------------------------------------

PREVIEWS: Final = Resource(made=_previews)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PREVIEWS", "PreviewKey", "Previews"]
