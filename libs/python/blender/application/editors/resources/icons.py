"""Native icons and theme-tinted packaged SVG previews."""

from collections.abc import Callable, Generator, Mapping
from contextlib import closing, contextmanager
from functools import cache, partial
from pathlib import Path
from types import MappingProxyType
from typing import Final, Literal, TYPE_CHECKING

import bpy
import bpy.utils.previews
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec
import numpy
from numpy.typing import NDArray
from rasm.editors.resources.previews import filled_u8
from rasm.editors.resources.theme import Color, display_color, Metrics, Theme

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.acquisitions import Tier
from rasm.addons.registration.declarations import Acquisitions, Declaration
from rasm.addons.registration.resources import Resource
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.structs import rna_definition
from rasm.records.faults import accumulated, Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Icon = rna_enums.IconItems | Path | bpy.types.ID
type IconValue = Callable[[Color], int]
type Widget = Callable[[bpy.types.ThemeUserInterface], bpy.types.ThemeWidgetColors]


class _IconSet:
    """Owns native preview IDs, lazily rasterized masters, and explicitly declared quarter-turns."""

    __slots__ = ("alpha", "collection", "folder", "turned")

    def __init__(self, collection: bpy.utils.previews.ImagePreviewCollection, folder: Path, /) -> None:
        self.collection, self.folder = collection, folder
        self.alpha: Callable[[Path], NDArray[numpy.float32]] = cache(partial(_rasterized, collection))
        self.turned: dict[Path, Path] = {}

    def master(self, source: Path, /) -> bool:
        return source.suffix == ".svg" and not source.is_absolute() and ".." not in source.parts and (self.folder / source).is_file()

    def icon(self, source: Path, /) -> Outcome[IconValue]:
        """Resolves one packaged icon to its runtime color variants."""
        turned = self.turned.get(source)
        master = turned or source
        if not self.master(master):
            return Error(Fault.of(Reason.ABSENT, self.folder, member=source))
        try:
            coverage = self.alpha(self.folder / master)
            return Ok(partial(self.tinted, repr((source, turned)), numpy.rot90(coverage) if turned is not None else coverage))
        except (OSError, RuntimeError, ValueError) as error:
            return Error(Fault.of(BlenderReason.REFUSED, self.folder / source, error))

    def tinted(self, source: str, coverage: NDArray[numpy.float32], color: Color, /) -> int:
        """Reuses immutable premultiplied preview pixels across every draw of a color variant."""
        channels = tuple(round(min(1.0, max(0.0, value)) * 255.0) for value in color)
        name = f"{source}:{bytes(channels).hex()}"
        preview: bpy.types.ImagePreview | None = self.collection.get(name)
        if preview is None:
            tinted = numpy.rint(coverage[..., None] * (channels[3] / 255.0) * numpy.asarray((*channels[:3], 255), dtype=numpy.float32)).astype(numpy.uint8)
            preview = self.collection.new(name)
            try:
                filled_u8(preview, tinted)
            except BaseException:
                del self.collection[name]
                raise
        return preview.icon_id


class Icons(msgspec.Struct, frozen=True, kw_only=True):
    """Packaged SVG icons and optional names for clockwise quarter-turns of their masters."""

    turned: Mapping[Path, Path] = MappingProxyType({})

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Scopes packaged and derived preview IDs to the installing extension."""

        @contextmanager
        def turning() -> Generator[Outcome[None]]:
            icons = _ICONS[identity]
            with_variants = accumulated(Ok(None) if icons.master(master) else Error(Fault.of(Reason.ABSENT, icons.folder, member=master)) for master in self.turned.values()).map(lambda _: None)
            prior = icons.turned
            try:
                if with_variants.is_ok():
                    icons.turned = {**prior, **self.turned}
                yield with_variants
            finally:
                icons.turned = prior

        return (_ICONS, (Tier.RESOURCES, turning()))

    @staticmethod
    def folder(identity: Identity) -> Path:
        """Returns the installed package's icon directory."""
        return identity.installed / "icons"

    @staticmethod
    def declarations(icon: Option[Icon]) -> tuple[Declaration, ...]:
        """Acquires the packaged icon resource only for a packaged path."""
        return (_ICONS,) if isinstance(icon.to_optional(), Path) else ()

    @staticmethod
    def value(identity: Identity, icon: Option[Icon]) -> Outcome[Option[IconValue]]:
        """Resolves a packaged, datablock, or built-in icon."""
        stated: Path | bpy.types.ID | str | None = icon.to_optional()
        match stated:
            case Path() as source:
                return _ICONS.get(identity).to_result_with(lambda: Fault.of(Reason.ABSENT, Icons.folder(identity), member=source)).bind(lambda icons: icons.icon(source)).map(Some)
            case bpy.types.ID() as block:
                return Ok(Some(lambda _color: bpy.types.UILayout.icon(block)))
            case str(name):
                return option.of_optional(_builtin_icon(name)).to_result_with(lambda: Fault.of(Reason.ABSENT, bpy.types.UILayout, member=name)).map(lambda item: Some(lambda _color: item.value))
            case None:
                return Ok(NOTHING)

    @staticmethod
    def tint(context: bpy.types.Context, emboss: Literal["NORMAL", "NONE", "NONE_OR_STATUS", "PULLDOWN_MENU", "PIE_MENU"], widget: Option[Widget], /, *, selected: bool) -> Color:
        """Returns the label color supplied by an embossed role or the current editor region."""
        metrics = Metrics.read(context)
        match emboss, widget, context.area, context.region:
            case "PULLDOWN_MENU", _, _, _:
                colors = metrics.theme.user_interface.wcol_menu_item
            case "PIE_MENU", _, _, _:
                colors = metrics.theme.user_interface.wcol_pie_menu
            case "NORMAL", Some(role), _, _:
                colors = role(metrics.theme.user_interface)
            case _, _, bpy.types.Area(type=space), bpy.types.Region(type=kind):
                theme = Theme(space=space, region=kind, preferences=metrics.preferences)
                return theme.text_hi if selected else theme.text
            case _:
                colors = metrics.theme.user_interface.wcol_regular
        return display_color(colors.text_sel if selected else colors.text)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _rasterized(collection: bpy.utils.previews.ImagePreviewCollection, source: Path, /) -> NDArray[numpy.float32]:
    """Returns bottom-first alpha from the native rasterizer."""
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
def _opened(identity: Identity, /) -> Generator[_IconSet]:
    with closing(bpy.utils.previews.new()) as collection:
        yield _IconSet(collection, Icons.folder(identity))


def _builtin_icon(name: str, /) -> bpy.types.EnumPropertyItem | None:
    prop = rna_definition(bpy.types.UILayout).functions["prop"].parameters["icon"]
    return prop.enum_items_static.get(name) if isinstance(prop, bpy.types.EnumProperty) else None


# --- [COMPOSITION] ----------------------------------------------------------------------

_ICONS: Final = Resource[_IconSet](made=_opened)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Icon", "IconValue", "Icons", "Widget"]
