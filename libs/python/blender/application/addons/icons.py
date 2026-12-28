"""Icons a layout draws beside text, packaged SVG files among them, and previews an extension writes pixels into."""

from collections import defaultdict, OrderedDict
from collections.abc import Callable, Generator, Hashable
from contextlib import closing, contextmanager
from dataclasses import dataclass
from functools import cache, partial
from itertools import count
from pathlib import Path
from typing import Final, Self, TYPE_CHECKING, TypedDict

import bpy
import bpy.utils.previews
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.registration.declarations import Declaration
from rasm.addons.screens.areas import AreaQuery
from rasm.addons.theme import Checker, CLEAR, Color, label_color, Metrics, WidgetRole
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.structs import rna_definition
from rasm.records.faults import Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums


# --- [VALUES] ---------------------------------------------------------------------------

_COLORS_PER_ICON: Final = 8

# --- [TYPES] ----------------------------------------------------------------------------

type Icon = rna_enums.IconItems | Path | bpy.types.ID | int


class IconKeywords(TypedDict, total=False):
    """Icon argument of a layout function."""

    icon: "rna_enums.IconItems"
    icon_value: int


@dataclass(frozen=True, slots=True)
class LayoutIcon:
    """Icon resolved for one extension: Blender's own by name, an SVG file of the extension, a data-block's, or a preview's by its number."""

    source: Icon | None
    value: Callable[[Color], int] | None = None

    @staticmethod
    def of(addon: Addon, source: Icon | None, /) -> "Outcome[LayoutIcon]":
        """Resolves the icon, refusing a name Blender lacks or a file the extension lacks."""
        match source:
            case None:
                return Ok(LayoutIcon(None))
            case Path():
                packaged = _PACKAGED.get(addon).to_result_with(lambda: Fault.of(Reason.ABSENT, icon_folder(addon), member=source))
                return packaged.bind(lambda icons: icons.value(source)).map(partial(LayoutIcon, source))
            case bpy.types.ID():
                return Ok(LayoutIcon(source, lambda _color: bpy.types.UILayout.icon(source)))
            case int():
                return Ok(LayoutIcon(source, lambda _color: source))
            case name:
                found = option.of_optional(_builtin_icon(name)).to_result_with(lambda: Fault.of(Reason.ABSENT, bpy.types.UILayout, member=name))
                return found.map(lambda value: LayoutIcon(name, lambda _color: value))

    @property
    def name(self) -> "rna_enums.IconItems":
        """Built-in icon for a layout function that takes a name alone, `NONE` for any other."""
        return "NONE" if self.source is None or isinstance(self.source, Path | bpy.types.ID | int) else self.source

    def keywords(self, layout: bpy.types.UILayout, context: bpy.types.Context, widget: WidgetRole | None = None, /, *, selected: bool = False) -> IconKeywords:
        """Keyword showing the icon, a packaged one in the text color of its widget."""
        match self.source, self.value:
            case str(), _:
                return {"icon": self.name}
            case _, None:
                return {}
            case Path(), tinted:
                return {"icon_value": tinted(label_color(context, layout.emboss, widget, selected=selected))}
            case _, value:
                return {"icon_value": value(CLEAR)}


class _PackagedIcons:
    """Preview collection of one extension's SVG files, each in the colors it was last drawn in."""

    __slots__ = ("alpha", "collection", "drawn", "folder")

    def __init__(self, collection: bpy.utils.previews.ImagePreviewCollection, folder: Path, /) -> None:
        self.collection, self.folder = collection, folder
        self.alpha: Callable[[Path], NDArray[numpy.float32]] = cache(partial(_rasterized, collection))
        self.drawn: defaultdict[str, OrderedDict[str, int]] = defaultdict(OrderedDict)

    def value(self, source: Path, /) -> Outcome[Callable[[Color], int]]:
        file = self.folder / source
        if source.suffix != ".svg" or source.is_absolute() or ".." in source.parts or not file.is_file():
            return Error(Fault.of(Reason.ABSENT, self.folder, member=source))
        try:
            return Ok(partial(self._tinted, source.as_posix(), self.alpha(file)))
        except (OSError, RuntimeError, ValueError) as error:
            return Error(Fault.of(BlenderReason.REFUSED, self.folder / source, error))

    def _tinted(self, source: str, coverage: NDArray[numpy.float32], color: Color, /) -> int:
        channels = tuple(round(min(1.0, max(0.0, value)) * 255.0) for value in color)
        name, drawn = f"{source}:{bytes(channels).hex()}", self.drawn[source]
        if name not in drawn:
            tinted = numpy.rint(coverage[..., None] * (channels[3] / 255.0) * numpy.asarray((*channels[:3], 255), dtype=numpy.float32)).astype(numpy.uint8)
            preview = self.collection.new(name)
            try:
                filled_u8(preview, tinted)
            except BaseException:
                del self.collection[name]
                raise
            drawn[name] = preview.icon_id
        drawn.move_to_end(name)
        for oldest in tuple(drawn)[:-_COLORS_PER_ICON]:
            del drawn[oldest], self.collection[oldest]
        return drawn[name]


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


def icon_declarations(icon: Icon | None, /) -> tuple[Declaration, ...]:
    """Returns the preview collection a packaged icon draws from, none for one Blender holds."""
    return (_PACKAGED,) if isinstance(icon, Path) else ()


def icon_folder(addon: Addon, /) -> Path:
    """Returns the installed extension's icon folder."""
    return addon.installed / "icons"


def _rasterized(collection: bpy.utils.previews.ImagePreviewCollection, source: Path, /) -> NDArray[numpy.float32]:
    name = source.as_posix()
    preview = collection.load(name, str(source), "IMAGE")
    try:
        dimensions = [0, 0]
        preview.image_size.foreach_get(dimensions)
        width, height = dimensions
        pixels = numpy.empty((height, width, 4), dtype=numpy.float32)
        preview.image_pixels_float.foreach_get(pixels.ravel())
        return numpy.ascontiguousarray(pixels[..., 3])
    finally:
        del collection[name]


@contextmanager
def _opened(addon: Addon, /) -> Generator[_PackagedIcons]:
    with closing(bpy.utils.previews.new()) as collection:
        yield _PackagedIcons(collection, icon_folder(addon))


@cache
def _builtin_icon(name: str, /) -> int | None:
    prop = rna_definition(bpy.types.UILayout).functions["prop"].parameters["icon"]
    item = prop.enum_items_static.get(name) if isinstance(prop, bpy.types.EnumProperty) else None
    return None if item is None else item.value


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
def _previews(_addon: object, /) -> Generator[Previews]:
    with closing(bpy.utils.previews.new()) as collection:
        yield Previews(collection)


# --- [COMPOSITION] ----------------------------------------------------------------------

_PACKAGED: Final = Resource[_PackagedIcons](made=_opened)

PREVIEWS: Final = Resource(made=_previews)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PREVIEWS", "Icon", "PreviewKey", "Previews"]
