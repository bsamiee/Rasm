"""Blender's icons, data-block icons, and packaged SVG icons drawn in the color of the text beside them."""

from collections import defaultdict, OrderedDict
from collections.abc import Callable, Generator, Mapping
from contextlib import closing, contextmanager
from functools import cache, partial
from pathlib import Path
from typing import Final, TYPE_CHECKING

import bpy
import bpy.utils.previews
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.addons.addon import Addon
from rasm.addons.lifecycle.resources import Resource
from rasm.addons.previews import filled_u8
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.theme import Color
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.structs import rna_definition
from rasm.records.faults import accumulated, Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [VALUES] ---------------------------------------------------------------------------

_COLORS_PER_ICON: Final = 8

# --- [TYPES] ----------------------------------------------------------------------------

type Icon = rna_enums.IconItems | Path | bpy.types.ID
type IconValue = Callable[[Color], int]


class _PackagedIcons:
    """Preview collection of one extension's SVG files, each in the colors it was last drawn in."""

    __slots__ = ("alpha", "collection", "drawn", "folder", "turns")

    def __init__(self, collection: bpy.utils.previews.ImagePreviewCollection, folder: Path, /) -> None:
        self.collection, self.folder = collection, folder
        self.alpha: Callable[[Path], NDArray[numpy.float32]] = cache(partial(_rasterized, collection))
        self.drawn: defaultdict[str, OrderedDict[str, int]] = defaultdict(OrderedDict)
        self.turns: Mapping[Path, Path] = {}

    def holds(self, source: Path, /) -> bool:
        return source.suffix == ".svg" and not source.is_absolute() and ".." not in source.parts and (self.folder / source).is_file()

    def value(self, source: Path, /) -> Outcome[IconValue]:
        turned = self.turns.get(source)
        file = turned or source
        if not self.holds(file):
            return Error(Fault.of(Reason.ABSENT, self.folder, member=source))
        try:
            coverage = self.alpha(self.folder / file)
            return Ok(partial(self._tinted, repr((source, turned)), numpy.rot90(coverage) if turned is not None else coverage))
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


class TurnedIcons(msgspec.Struct, frozen=True, kw_only=True):
    """Icons that are another packaged SVG turned a quarter clockwise, by the path each is named with."""

    turns: Mapping[Path, Path]

    def declarations(self, addon: Addon) -> Declarations:
        """Holds the names while the extension stays registered."""

        @contextmanager
        def turning() -> Generator[Outcome[None]]:
            icons = _PACKAGED[addon]
            present = accumulated(Ok(None) if icons.holds(file) else Error(Fault.of(Reason.ABSENT, icons.folder, member=file)) for file in self.turns.values()).map(lambda _: None)
            prior = icons.turns
            try:
                if present.is_ok():
                    icons.turns = {**prior, **self.turns}
                yield present
            finally:
                icons.turns = prior

        return (_PACKAGED, turning())


# --- [OPERATIONS] -----------------------------------------------------------------------


def icon_value(addon: Addon, icon: Option[Icon], /) -> Outcome[Option[IconValue]]:
    """Resolves an icon to the number a layout draws it by in a text color."""
    stated: Path | bpy.types.ID | str | None = icon.to_optional()
    match stated:
        case Path() as source:
            return _PACKAGED.get(addon).to_result_with(lambda: Fault.of(Reason.ABSENT, icon_folder(addon), member=source)).bind(lambda icons: icons.value(source)).map(Some)
        case bpy.types.ID() as block:
            return Ok(Some(lambda _color: bpy.types.UILayout.icon(block)))
        case str(name):
            return option.of_optional(_builtin_icon(name)).to_result_with(lambda: Fault.of(Reason.ABSENT, bpy.types.UILayout, member=name)).map(lambda item: Some(lambda _color: item.value))
        case None:
            return Ok(NOTHING)


def icon_declarations(icon: Option[Icon], /) -> tuple[Declaration, ...]:
    """Returns the preview collection a packaged icon draws from, none for one Blender holds."""
    return (_PACKAGED,) if isinstance(icon.to_optional(), Path) else ()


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


def _builtin_icon(name: str, /) -> bpy.types.EnumPropertyItem | None:
    prop = rna_definition(bpy.types.UILayout).functions["prop"].parameters["icon"]
    return prop.enum_items_static.get(name) if isinstance(prop, bpy.types.EnumProperty) else None


# --- [COMPOSITION] ----------------------------------------------------------------------

_PACKAGED: Final = Resource[_PackagedIcons](made=_opened)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Icon", "TurnedIcons", "icon_value"]
