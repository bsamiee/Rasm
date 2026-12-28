"""What a tile shows and is drawn over: the finished render captured for it, the plan of its effects, and the requests a scene still waits for."""

from collections.abc import Hashable, Mapping
from functools import cached_property, partial
from typing import Self

import bpy
from cachetools import LRUCache
from expression import Error, NOTHING, Ok, Option, Some
import msgspec
import numpy
from numpy.typing import NDArray
import OpenImageIO
import PyOpenColorIO

from rasm.addons.icons import PreviewKey
from rasm.compositing.effects.declaration import EffectScale, Entry
from rasm.compositing.stacks.layers import LayerStack
from rasm.compositing.stacks.looks import Look
from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.rna.values import Value
from rasm.nodes.settings.contents import EditorSettings
from rasm.rasters.color.viewing import converted_image
from rasm.rasters.files.images import ImageFile
from rasm.rasters.frames import Raster, Rectangle
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.hashes import content_hash, ContentHash
from rasm.render.previews.compositor import RoutedEntry
from rasm.render.previews.feeds import PreviewPriority

# --- [TYPES] ----------------------------------------------------------------------------

# --- [PICTURES]


class EffectPreview(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """A rendered preview's identity, associated display pixels in top-first rows, and matched framing."""

    key: Hashable
    pixels: NDArray[numpy.float32]
    data: Raster
    camera: Raster


class Proxy(msgspec.Struct, frozen=True, kw_only=True, eq=False, dict=True):
    """Last finished render's encoded pixels, native fitted windows, and captured data and camera grids."""

    file: ImageFile
    encoding: Option[PyOpenColorIO.Processor]
    data: Raster
    camera: Raster
    number: int | None
    time: SceneFrame

    @cached_property
    def key(self) -> ContentHash:
        """Content identity of the stored plane and framing."""
        return content_hash(
            Proxy, self.data, self.camera, self.number, self.time, self.file.colorspace, self.encoding.map(lambda source: source.getCacheID()).to_optional(), arrays=(self.file.pixels,)
        )

    def fitted(self, side: int) -> Outcome[Self]:
        """Fits stored pixels inside `side` (`EffectScale.BROAD`), retaining native windows and original camera grid."""
        return self.file.fitted((side, side)).map(lambda file: msgspec.structs.replace(self, file=file, data=msgspec.structs.replace(self.data, shape=(file.header.height, file.header.width))))

    def cropped(self, side: int, *, crop: Option[Rectangle] = NOTHING) -> Outcome[Self]:
        """Extracts a 1:1 native-resolution pixel crop (`EffectScale.FINE`) centered on `crop` without downscaling."""
        height, width = self.file.pixels.shape[:2]
        crop_w = max(1, min(side, width))
        crop_h = max(1, min(side, height))
        cx = crop.map(lambda region: (region.left + region.right) * 0.5).default_value(0.5)
        cy = crop.map(lambda region: (region.bottom + region.top) * 0.5).default_value(0.5)
        x0 = max(0, min(width - crop_w, round(cx * width - crop_w * 0.5)))
        y0 = max(0, min(height - crop_h, round((1.0 - cy) * height - crop_h * 0.5)))
        sub = numpy.ascontiguousarray(self.file.pixels[y0 : y0 + crop_h, x0 : x0 + crop_w], dtype=numpy.float32)
        bounds = self.data.bounds
        span_x = bounds.right - bounds.left
        span_y = bounds.top - bounds.bottom
        sub_bounds = Rectangle(
            left=bounds.left + (x0 / width) * span_x,
            right=bounds.left + ((x0 + crop_w) / width) * span_x,
            top=bounds.top - (y0 / height) * span_y,
            bottom=bounds.top - ((y0 + crop_h) / height) * span_y,
        )
        cropped_header = OpenImageIO.ImageSpec(self.file.header)
        cropped_header.width = crop_w
        cropped_header.height = crop_h
        cropped_header.full_width = crop_w
        cropped_header.full_height = crop_h
        sub_file = ImageFile(pixels=sub, colorspace=self.file.colorspace, header=cropped_header)
        return Ok(msgspec.structs.replace(self, file=sub_file, data=Raster(bounds=sub_bounds, shape=(crop_h, crop_w))))


# --- [REQUESTS]

type TileRequest = tuple[Tiled, int, EffectScale, Option[Rectangle]]


class TileEdit(msgspec.Struct, frozen=True, kw_only=True):
    """Native stack entry and input values to try in its preview copy."""

    name: str
    values: Mapping[Identifier, Value | EditorSettings]


type Tiled = Entry | LayerStack | Look[LayerStack] | TileEdit | str | tuple[Entry, ...]


class TilePlan(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Routed, offered, and layer-stack preview entries for one tile render."""

    routed: tuple[RoutedEntry, ...]
    offered: tuple[Entry, ...]
    stack: LayerStack | None = None


class TileRequests:
    """What each tile asks for, by its rank and slot, with the token its picture is published under and the picture once there is one."""

    __slots__ = ("held",)

    def __init__(self) -> None:
        self.held: dict[tuple[PreviewPriority, Hashable], tuple[TileRequest, object, Option[EffectPreview | PreviewKey]]] = {}

    def wanting(self, slot: tuple[PreviewPriority, Hashable], request: TileRequest, /) -> tuple[bool, object, Option[EffectPreview | PreviewKey]]:
        """Asks for a tile and returns whether that is new, the token to publish under, and the picture it has."""
        match self.held.get(slot):
            case (prior, token, picture) if prior == request:
                return False, token, picture
            case _:
                self.held[slot] = request, (token := object()), NOTHING
                return True, token, NOTHING

    def published(self, slot: tuple[PreviewPriority, Hashable], token: object, picture: EffectPreview | PreviewKey, /) -> bool:
        """Gives a tile its picture, unless it asks for another by now."""
        match self.held.get(slot):
            case (request, prior, _) if prior is token:
                self.held[slot] = request, token, Some(picture)
                return True
            case _:
                return False


class TileState:
    """Render proxy, tile cache, and active requests per source scene."""

    __slots__ = ("cache", "proxy", "requests")

    def __init__(self) -> None:
        """Holds no proxy, empty bounded LRU cache, and no request."""
        self.proxy: Option[Proxy] = NOTHING
        capacity = bpy.app.render_preview_size**2 * 4 * numpy.dtype(numpy.float32).itemsize * 256
        self.cache: LRUCache[ContentHash, EffectPreview] = LRUCache(capacity, getsizeof=lambda preview: int(preview.pixels.nbytes))
        self.requests = TileRequests()

    def invalidated(self, *, source_changed: bool = False) -> None:
        """Retires stale completions, drops LRU cache on source change, and requeues active requests."""
        if source_changed:
            self.cache.clear()
        self.requests.held = {slot: (request, object(), NOTHING if source_changed else preview) for slot, (request, _, preview) in self.requests.held.items() if slot[0] is PreviewPriority.ACTIVE}


# --- [OPERATIONS] -----------------------------------------------------------------------


def prepare_proxy(config: PyOpenColorIO.Config, proxy: Option[Proxy], side: int, *, scale: EffectScale = EffectScale.BROAD, crop: Option[Rectangle] = NOTHING) -> Outcome[Option[Proxy]]:
    """Converts to scene linear and fits or crops the source to the requested extent."""

    def converted(held: Proxy) -> Outcome[Proxy]:
        resize = partial(Proxy.cropped, side=side, crop=crop) if scale is EffectScale.FINE else partial(Proxy.fitted, side=side)
        return converted_image(config, PyOpenColorIO.ROLE_SCENE_LINEAR, held.file, source=held.encoding).map(lambda linear: msgspec.structs.replace(held, file=linear)).bind(resize)

    return proxy.map(lambda held: converted(held).map(Some)).default_value(Ok(NOTHING))


def effect_preview(key: Hashable, pixels: NDArray[numpy.float32], proxy: Proxy) -> Outcome[EffectPreview]:
    """Validates preview RGBA shape against `proxy.data.shape` and freezes the pixel array."""
    match pixels.shape:
        case shape if shape == (*proxy.data.shape, 4):
            pixels.setflags(write=False)
            return Ok(EffectPreview(key=key, pixels=pixels, data=proxy.data, camera=proxy.camera))
        case shape:
            return Error(Fault.of(Reason.OUTSIDE, EffectPreview, shape, member=f"RGBA preview with source extent {proxy.data.shape}"))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["TileEdit", "Tiled"]
