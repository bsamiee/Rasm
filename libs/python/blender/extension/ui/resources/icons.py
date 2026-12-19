"""Packaged SVG icons drawn as packed 8-bit previews tinted in the text color of the widget or region holding them, quarter-turned variants, data-block icons, and built-in icon values."""

from collections.abc import Callable, Generator, Hashable, Mapping
from contextlib import contextmanager, nullcontext
from pathlib import Path
from types import MappingProxyType
from typing import Final, Self, TYPE_CHECKING

import bpy
import bpy.utils.previews
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.records.faults import accumulated, Fault, Outcome, Reason, typed

from ...data.lifecycle.acquisitions import Tier
from ...data.lifecycle.identity import Identity
from ...data.lifecycle.registration import Acquisitions, Declaration, Resource
from ...data.rna.paths import rna_definition
from .previews import filled_u8, PREVIEWS
from .theme import Color, display_color, Metrics, Theme

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Icon = rna_enums.IconItems | Path | bpy.types.ID
type IconValue = Callable[[Hashable, Color], int]
type Widget = Callable[[bpy.types.ThemeUserInterface], bpy.types.ThemeWidgetColors]

# --- [CONSTANTS] ------------------------------------------------------------------------

ICON: Final = typed(bpy.types.EnumProperty, bpy.types.UILayout, rna_definition(bpy.types.UILayout).functions["prop"].parameters["icon"])
WIDGET_ROLES: Final[tuple[str, ...]] = tuple(
    prop.identifier
    for prop in rna_definition(bpy.types.ThemeUserInterface).properties
    if isinstance(prop, bpy.types.PointerProperty) and prop.fixed_type == rna_definition(bpy.types.ThemeWidgetColors)
)

# --- [SERVICES] -------------------------------------------------------------------------


class IconSet:
    """Coverage of one extension's packaged icons, rows bottom first, and one packed 8-bit tinted preview per icon and place."""

    __slots__ = ("collection", "coverage", "tints")

    def __init__(self, collection: bpy.utils.previews.ImagePreviewCollection, coverage: dict[Path, NDArray[numpy.float32]]) -> None:
        """Holds the collection and icon coverage with no tinted preview."""
        self.collection, self.coverage = collection, coverage
        self.tints: dict[str, Color] = {}

    @classmethod
    def loaded(cls, identity: Identity) -> Self:
        """Reads the alpha of every packaged SVG icon at the size the host rasterizes it, dropping each untinted preview."""
        collection = PREVIEWS[identity].collection

        def alpha(entry: Path) -> tuple[Path, NDArray[numpy.float32]]:
            icon = Path(entry.name)
            preview = collection.load(icon.as_posix(), str(entry), "IMAGE")
            width, height = preview.image_size[0], preview.image_size[1]
            pixels = numpy.empty(width * height * 4, dtype=numpy.float32)
            preview.image_pixels_float.foreach_get(pixels)
            del collection[icon.as_posix()]
            return icon, pixels.reshape(height, width, 4)[..., 3]

        return cls(collection=collection, coverage=dict(alpha(entry) for entry in Icons.folder(identity).iterdir() if entry.suffix == ".svg"))

    def turned(self, identity: Identity, variants: Mapping[Path, Path]) -> Outcome[None]:
        """Adds each variant as its master turned a quarter clockwise, the host's bottom-first rows turning a quarter counterclockwise."""
        missing = tuple(master for master in variants.values() if master not in self.coverage)
        self.coverage.update({variant: numpy.ascontiguousarray(numpy.rot90(self.coverage[master])) for variant, master in variants.items()} if not missing else {})
        return accumulated(Error(Fault.of(Reason.ABSENT, Icons.folder(identity), member=master)) for master in missing).map(lambda _: None)

    def tinted(self, source: Path, place: Hashable, color: Color) -> int:
        """Returns the icon ID of the source's packed 8-bit preview at the place, rewritten only when its color changes."""
        name = repr((source.as_posix(), place))
        preview = self.collection.get(name) or self.collection.new(name)
        match self.tints.get(name) == color:
            case False:
                coverage = self.coverage[source]
                tinted_f32 = coverage[..., None] * numpy.asarray((*color[:3], 1.0), dtype=numpy.float32)
                tinted_u8 = numpy.rint(numpy.clip(tinted_f32, 0.0, 1.0) * 255.0).astype(numpy.uint8)
                filled_u8(preview, tinted_u8, (coverage.shape[1], coverage.shape[0]))
                self.tints[name] = color
            case True:
                pass
        return preview.icon_id


class Icons(msgspec.Struct, frozen=True, kw_only=True):
    """Packaged SVG icons of one extension and quarter-turned variants keyed by the name rows state, each drawn in the text color of what holds it."""

    turned: Mapping[Path, Path] = MappingProxyType({})

    # --- [REGISTRATION]

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Builds the icon set, then adds the turned variants in the resources tier."""

        @contextmanager
        def turning() -> Generator[Outcome[None]]:
            """Adds the turned variants."""
            yield ICONS[identity].turned(identity, self.turned)

        return (ICONS, (Tier.RESOURCES, turning()))

    # --- [READS]

    @staticmethod
    def folder(identity: Identity) -> Path:
        """Returns packaged icon folder."""
        return identity.installed / "icons"

    @staticmethod
    def declarations(icon: Option[Icon]) -> tuple[Declaration, ...]:
        """Icon set a packaged icon reads, none for a stock icon or data-block preview."""
        return tuple(ICONS for _ in icon.filter(lambda held: isinstance(held, Path)).to_list())

    @staticmethod
    def value(identity: Identity, icon: Option[Icon]) -> Outcome[Option[IconValue]]:
        """Returns the icon value at a place and text color: a packaged icon's preview tinted there, a data-block's preview icon, or a built-in icon's value."""
        stated: Option[Path | bpy.types.ID | str] = icon
        match stated:
            case Some(Path() as source):
                return (
                    ICONS
                    .get(identity)
                    .filter(lambda icons: source in icons.coverage)
                    .to_result_with(lambda: Fault.of(Reason.ABSENT, Icons.folder(identity), member=source))
                    .map(lambda icons: Some(lambda place, color: icons.tinted(source, place, color)))
                )
            case Some(bpy.types.ID() as block):
                return Ok(Some(lambda _place, _color: bpy.types.UILayout.icon(block)))
            case Some(str(name)):
                return (
                    ICON
                    .bind(lambda prop: option.of_optional(prop.enum_items.get(name)).to_result_with(lambda: Fault.of(Reason.ABSENT, bpy.types.UILayout, member=name)))
                    .map(lambda item: item.value)
                    .map(lambda value: Some(lambda _place, _color: value))
                )
            case _:
                return Ok(NOTHING)

    @staticmethod
    def tint(emboss: str, area: bpy.types.Area | None, region: bpy.types.Region | None, widget: Option[Widget], *, selected: bool) -> tuple[Hashable, Color]:
        """Returns a stable non-pointer place key and text color of a button drawn in an editor region, selected text while selected."""
        preferences = Metrics.read().preferences
        ui = preferences.themes[0].user_interface
        match emboss, widget, area, region:
            case "PULLDOWN_MENU", _, _, _:
                role, colors = "wcol_menu_item", ui.wcol_menu_item
            case "PIE_MENU", _, _, _:
                role, colors = "wcol_pie_menu", ui.wcol_pie_menu
            case "NORMAL", Some(own), _, _:
                colors = own(ui)
                role = next((name for name in WIDGET_ROLES if getattr(ui, name) == colors), "wcol_regular")
            case _, _, bpy.types.Area(type=space), bpy.types.Region(type=kind):
                theme = Theme(space=space, region=kind, preferences=preferences)
                return (space, kind, selected), theme.text_hi if selected else theme.text
            case _:
                role, colors = "wcol_regular", ui.wcol_regular
        return (role, selected), display_color(colors.text_sel if selected else colors.text)


# --- [COMPOSITION] ----------------------------------------------------------------------

ICONS: Final = Resource[IconSet](made=lambda identity: nullcontext(IconSet.loaded(identity)), prerequisites=(PREVIEWS,))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Icon", "IconValue", "Icons", "Widget"]
