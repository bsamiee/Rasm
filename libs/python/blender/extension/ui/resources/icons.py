"""Native icons and theme-tinted packaged SVG previews."""

from collections.abc import Callable, Generator, Mapping
from contextlib import closing, contextmanager
from functools import partial
from pathlib import Path
from types import MappingProxyType
from typing import Final, Literal, TYPE_CHECKING

import bpy
import bpy.utils.previews
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records.faults import accumulated, Fault, Outcome, Reason

from ...data.lifecycle.acquisitions import Tier
from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import Acquisitions, Declaration, Resource
from ...data.rna.paths import rna_definition
from ...errors import HostReason
from .previews import filled_u8
from .theme import Color, Metrics, Theme, widget_colors

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Icon = rna_enums.IconItems | Path | bpy.types.ID
type IconValue = Callable[[Color], int]
type Widget = Callable[[bpy.types.ThemeUserInterface], bpy.types.ThemeWidgetColors]

# --- [SERVICES] -------------------------------------------------------------------------


class _IconSet:
    """Owns native preview IDs, lazily rasterized masters, and explicitly declared quarter-turns."""

    __slots__ = ("collection", "coverage", "folder", "masters", "turned")

    def __init__(self, collection: bpy.utils.previews.ImagePreviewCollection, folder: Path, /) -> None:
        self.collection, self.folder = collection, folder
        self.masters = frozenset(path.relative_to(folder) for path in folder.rglob("*.svg"))
        self.coverage: dict[Path, NDArray[numpy.float32]] = {}
        self.turned: dict[Path, Path] = {}

    def variants(self, turned: Mapping[Path, Path], /) -> Outcome[None]:
        """Registers quarter-turn sources against the packaged masters."""

        def registered(_: tuple[None, ...]) -> None:
            self.turned.update(turned)

        return accumulated(Ok(None) if master in self.masters else Error(Fault.of(Reason.ABSENT, self.folder, member=master)) for master in turned.values()).map(registered)

    def alpha(self, source: Path, /) -> NDArray[numpy.float32]:
        """Returns bottom-first alpha from the native rasterizer."""
        match self.coverage.get(source):
            case numpy.ndarray() as held:
                return held
            case _:
                master = self.turned.get(source)
                name = (master if master is not None else source).as_posix()
                preview = self.collection.load(name, str(self.folder / name), "IMAGE")
                try:
                    size = preview.image_size
                    width, height = size[0], size[1]
                    pixels = numpy.empty((height, width, 4), dtype=numpy.float32)
                    preview.image_pixels_float.foreach_get(pixels.ravel())
                    alpha = pixels[..., 3]
                    held = numpy.ascontiguousarray(numpy.rot90(alpha) if master is not None else alpha)
                    self.coverage[source] = held
                    return held
                finally:
                    del self.collection[name]

    def icon(self, source: Path, /) -> Outcome[IconValue]:
        """Resolves one packaged icon to its runtime color variants."""
        match source in self.masters or source in self.turned:
            case True:
                try:
                    return Ok(partial(self.tinted, source, self.alpha(source)))
                except (OSError, RuntimeError, ValueError) as error:
                    return Error(Fault.of(HostReason.REFUSED, self.folder / source, error))
            case False:
                return Error(Fault.of(Reason.ABSENT, self.folder, member=source))

    def tinted(self, source: Path, coverage: NDArray[numpy.float32], color: Color, /) -> int:
        """Reuses immutable premultiplied preview pixels across every draw of a color variant."""
        channels = tuple(round(min(1.0, max(0.0, value)) * 255.0) for value in color)
        name = repr((source.as_posix(), channels))
        match self.collection.get(name):
            case bpy.types.ImagePreview() as preview:
                return preview.icon_id
            case _:
                tinted = numpy.rint(coverage[..., None] * (channels[3] / 255.0) * numpy.asarray((*channels[:3], 255), dtype=numpy.float32)).astype(numpy.uint8)
                preview = self.collection.new(name)
                filled_u8(preview, tinted)
                return preview.icon_id


@contextmanager
def _opened(identity: Identity, /) -> Generator[_IconSet]:
    with closing(bpy.utils.previews.new()) as collection:
        yield _IconSet(collection, Icons.folder(identity))


_ICONS: Final = Resource[_IconSet](made=_opened)


class Icons(msgspec.Struct, frozen=True, kw_only=True):
    """Packaged SVG icons and optional names for clockwise quarter-turns of their masters."""

    turned: Mapping[Path, Path] = MappingProxyType({})

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Scopes packaged and derived preview IDs to the installing extension."""

        @contextmanager
        def turning() -> Generator[Outcome[None]]:
            yield _ICONS[identity].variants(self.turned)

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
                colors = metrics.ui.wcol_menu_item
            case "PIE_MENU", _, _, _:
                colors = metrics.ui.wcol_pie_menu
            case "NORMAL", Some(role), _, _:
                colors = role(metrics.ui)
            case _, _, bpy.types.Area(type=space), bpy.types.Region(type=kind):
                theme = Theme(space=space, region=kind, preferences=metrics.preferences)
                return theme.text_hi if selected else theme.text
            case _:
                colors = metrics.ui.wcol_regular
        return widget_colors(colors, selected=selected)[2]


def _builtin_icon(name: str, /) -> bpy.types.EnumPropertyItem | None:
    prop = rna_definition(bpy.types.UILayout).functions["prop"].parameters["icon"]
    return prop.enum_items_static.get(name) if isinstance(prop, bpy.types.EnumProperty) else None


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Icon", "IconValue", "Icons", "Widget"]
