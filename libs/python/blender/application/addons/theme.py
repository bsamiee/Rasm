"""Colors, sizes and fonts of the interface as the user's preferences set them."""

from collections.abc import Callable, Iterable
from colorsys import hls_to_rgb, rgb_to_hls
from enum import IntEnum
import math
from typing import Final, Literal, Self, SupportsFloat, TYPE_CHECKING

import bpy
from expression import Option, Some
import gpu
import mathutils
import msgspec
import numpy

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Color = tuple[float, float, float, float]

CLEAR: Final[Color] = (0.0, 0.0, 0.0, 0.0)

type Shade = mathutils.Color | Iterable[float]
type WidgetRole = Callable[[bpy.types.ThemeUserInterface], bpy.types.ThemeWidgetColors]


class Spacing(IntEnum):
    """Unscaled interface style spacings no RNA member exposes, truncated to device pixels after interface scaling."""

    COLUMN = 8
    TEMPLATE = 5
    BOX = 5
    BUTTON_X = 8
    BUTTON_Y = 2
    PANEL = 8
    PANEL_OUTER = 4


class Checker(msgspec.Struct, frozen=True, kw_only=True):
    """Transparency checker, cell size in device pixels."""

    primary: Color
    secondary: Color
    cell: int


class Metrics(msgspec.Struct, frozen=True, kw_only=True):
    """Interface scale and pixel size with Blender's derived sizes."""

    scale: float
    pixel_size: int
    preferences: bpy.types.Preferences

    @classmethod
    def read(cls, context: bpy.types.Context | None = None, /) -> Self:
        """Reads metrics from running preferences, falling back to view scale while no window sets system scale."""
        match (context if context is not None else bpy.context).preferences:
            case bpy.types.Preferences(system=system, view=view) as preferences:
                return cls(scale=system.ui_scale if system.ui_scale > 0.0 else view.ui_scale, pixel_size=int(system.pixel_size), preferences=preferences)
            case other:
                raise TypeError(other)

    # --- [SIZES]

    def scaled(self, value: float) -> numpy.float32:
        """Multiplies by interface scale in float32."""
        return numpy.float32(self.scale) * numpy.float32(value)

    def spaced(self, spacing: Spacing) -> int:
        """Returns a style spacing in device pixels."""
        return int(self.scaled(spacing))

    @property
    def unit(self) -> int:
        """Widget unit in device pixels."""
        return math.floor(float(self.scaled(18.0)) + 0.5) + 2 * self.pixel_size

    @property
    def header(self) -> int:
        """Area header height in device pixels."""
        return self.unit + int(self.scaled(6.0))

    @property
    def panel_header(self) -> int:
        """Panel header height in device pixels."""
        return int(self.unit * 1.25)

    @property
    def margin(self) -> float:
        """Panel inset from a region edge in device pixels, 0.4 widget units."""
        return self.unit * 0.4

    @property
    def preview(self) -> float:
        """Height in device pixels `template_preview` opens a preview at, 7.6 widget units."""
        return self.unit * 7.6

    def line(self, width: float) -> float:
        """Returns device-pixel line width."""
        return max(1.0, float(numpy.float32(width) * self.pixel_size))

    # --- [STYLES]

    @property
    def theme(self) -> bpy.types.Theme:
        """Active Blender theme."""
        return self.preferences.themes[0]

    @property
    def styles(self) -> bpy.types.ThemeStyle:
        """Active UI font roles for use with the default BLF face."""
        return self.preferences.ui_styles[0]

    def font(self, style: bpy.types.ThemeFontStyle, factor: float = 1.0) -> float:
        """Returns a theme font style's size times `factor` in device pixels."""
        return float(self.scaled(style.points * factor))

    def checker(self) -> Checker:
        """Reads transparency checker."""
        ui = self.theme.user_interface
        return Checker(primary=display_color(ui.transparent_checker_primary), secondary=display_color(ui.transparent_checker_secondary), cell=ui.transparent_checker_size * self.pixel_size)


class Theme(msgspec.Struct, frozen=True, kw_only=True):
    """Theme colors of one editor region."""

    space: "rna_enums.SpaceTypeItems"
    region: "rna_enums.RegionTypeItems"
    preferences: bpy.types.Preferences

    @property
    def editor(self) -> bpy.types.ThemeSpaceGeneric | bpy.types.ThemeSpaceGradient:
        """Editor theme space, Project Settings reading Preferences and the 3D View answering a space the theme lacks."""
        theme = self.preferences.themes[0]
        match self.space, self.space.lower():
            case "PROJECT", _:
                return theme.preferences.space
            case _, member if member in theme.bl_rna.properties and isinstance(space := getattr(theme, member).space, bpy.types.ThemeSpaceGeneric | bpy.types.ThemeSpaceGradient):
                return space
            case _:
                return theme.view_3d.space

    @property
    def text(self) -> Color:
        """Text color."""
        theme = self.preferences.themes[0]
        match self.space, self.region:
            case (_, "UI" | "TOOLS") | ("PROPERTIES" | "PREFERENCES" | "PROJECT", _):
                return display_color(theme.user_interface.panel_text)
            case _, "CHANNELS":
                return display_color(theme.regions.channels.text)
            case _, "SCRUBBING":
                return display_color(theme.regions.scrubbing.text)
            case _:
                return display_color(self.editor.text)

    @property
    def text_hi(self) -> Color:
        """Highlighted text color."""
        match self.region:
            case "CHANNELS":
                return display_color(self.preferences.themes[0].regions.channels.text_selected)
            case "SCRUBBING":
                return self.text
            case _:
                return display_color(self.editor.text_hi)

    @property
    def back(self) -> Color:
        """Region background display color, opaque unless the region overlaps."""
        theme = self.preferences.themes[0]
        match self.space, self.region:
            case "SEQUENCE_EDITOR", "PREVIEW":
                stored = theme.sequence_editor.preview_back
            case _, "WINDOW" | "PREVIEW":
                space = self.editor
                stored = space.gradients.high_gradient if isinstance(space, bpy.types.ThemeSpaceGradient) else space.back
            case _, "HEADER" | "FOOTER" | "TOOL_HEADER":
                stored = self.editor.header
            case _, "CHANNELS":
                stored = theme.regions.channels.back
            case _, "SCRUBBING":
                return display_color(theme.regions.scrubbing.back)
            case _, "NAVIGATION_BAR":
                stored = theme.regions.sidebars.tab_back
            case _, "ASSET_SHELF":
                stored = theme.regions.asset_shelf.back
            case _, "ASSET_SHELF_HEADER":
                stored = theme.regions.asset_shelf.header_back
            case _:
                stored = theme.regions.sidebars.back
        red, green, blue, alpha = display_color(stored)
        return (red, green, blue, alpha if overlaps(self.preferences, self.space, self.region) else 1.0)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [COLORS]


def display_color(values: Shade) -> Color:
    """Returns display-encoded RGBA with opaque alpha for RGB input."""
    if isinstance(values, mathutils.Color):
        return values.r, values.g, values.b, 1.0
    if not isinstance(values, Iterable):
        raise TypeError(values)
    channels: Iterable[object] = values
    match tuple(float(channel) for channel in channels if isinstance(channel, SupportsFloat)):
        case (red, green, blue, *alpha):
            return red, green, blue, alpha[0] if alpha else 1.0
        case _:
            raise ValueError(values)


def label_color(context: bpy.types.Context, emboss: Literal["NORMAL", "NONE", "NONE_OR_STATUS", "PULLDOWN_MENU", "PIE_MENU"], widget: Option[WidgetRole], /, *, selected: bool) -> Color:
    """Returns the text color a layout gives a label, from its embossed role or the region it sits in."""
    metrics = Metrics.read(context)
    ui = metrics.theme.user_interface
    match emboss, widget, context.area, context.region:
        case "PULLDOWN_MENU", _, _, _:
            colors = ui.wcol_menu_item
        case "PIE_MENU", _, _, _:
            colors = ui.wcol_pie_menu
        case "NORMAL", Some(role), _, _:
            colors = role(ui)
        case _, _, bpy.types.Area(type=space), bpy.types.Region(type=kind):
            theme = Theme(space=space, region=kind, preferences=metrics.preferences)
            return theme.text_hi if selected else theme.text
        case _:
            colors = ui.wcol_regular
    return display_color(colors.text_sel if selected else colors.text)


def widget_colors(widget: bpy.types.ThemeWidgetColors, /, *, selected: bool = False, hovered: bool = False) -> tuple[Color, Color, Color]:
    """Returns a native widget role's unshaded fill, outline, and text."""
    if selected:
        return display_color(widget.inner_sel), display_color(widget.outline_sel), display_color(widget.text_sel)
    fill, outline, text = map(display_color, (widget.inner, widget.outline, widget.text))
    if not hovered:
        return fill, outline, text
    weights = (0.2126, 0.7152, 0.0722)
    dark = math.sumprod(text[:3], weights) > math.sumprod(fill[:3], weights)
    red, green, blue, alpha = ((rest + active) * 0.5 for rest, active in zip(outline, display_color(widget.outline_sel), strict=True))
    fill_factor, text_factor = (1.2, 1.25) if dark else (1.1, 0.8)
    return _hovered(fill, fill_factor), (red, green, blue, alpha), _hovered(text, text_factor)


def _hovered(color: Color, factor: float, /) -> Color:
    hue, lightness, saturation = rgb_to_hls(*color[:3])
    return (*hls_to_rgb(hue, min(1.0, lightness * factor), min(1.0, saturation * 1.15)), color[3])


def shaded_color(color: Color, offset: int, /) -> Color:
    """Offsets RGB by a native theme color amount in byte units and keeps alpha."""
    shade = offset / 255.0
    red, green, blue = (min(1.0, max(0.0, channel + shade)) for channel in color[:3])
    return red, green, blue, color[3]


# --- [DISPLAY]


def hdr_active(window: bpy.types.Window | None, scene: bpy.types.Scene | None, /) -> bool:
    """Reads whether the backend, window and chosen scene can output HDR."""
    try:
        return bool(window is not None and window.support_hdr_color and scene is not None and scene.view_settings.is_hdr and gpu.capabilities.hdr_support_get())
    except SystemError:
        return False


def overlaps(preferences: bpy.types.Preferences, space: "rna_enums.SpaceTypeItems", region: "rna_enums.RegionTypeItems") -> bool:
    """Returns whether a region of the editor draws over its window region under the region overlap preference and the 3D View header alpha."""
    match space, region:
        case _, "HUD":
            return True
        case _ if not preferences.system.use_region_overlap:
            return False
        case "VIEW_3D", "HEADER":
            return display_color(preferences.themes[0].view_3d.space.header)[3] < 1.0
        case "NODE_EDITOR" | "VIEW_3D" | "IMAGE_EDITOR", "TOOLS" | "UI" | "ASSET_SHELF" | "ASSET_SHELF_HEADER":
            return True
        case "VIEW_3D" | "IMAGE_EDITOR", "TOOL_PROPS" | "FOOTER" | "TOOL_HEADER":
            return True
        case _:
            return False


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CLEAR", "Checker", "Color", "Metrics", "Spacing", "Theme", "display_color", "hdr_active"]
