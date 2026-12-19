"""Theme colors, region overlap, HDR display capabilities, and interface metrics."""

from collections.abc import Iterable
from colorsys import hls_to_rgb, rgb_to_hls
from enum import IntEnum
import math
from typing import Final, Self, SupportsFloat, TYPE_CHECKING

import bpy
import gpu
import mathutils
import msgspec
import numpy

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Color = tuple[float, float, float, float]
type Shade = mathutils.Color | bpy.types.bpy_prop_array | Iterable[float]


class Spacing(IntEnum):
    """Unscaled interface style spacings no RNA member exposes, truncated to device pixels after interface scaling."""

    COLUMN = 8
    TEMPLATE = 5
    BOX = 5
    BUTTON_X = 8
    BUTTON_Y = 2
    PANEL = 8
    PANEL_OUTER = 4


# --- [CONSTANTS] ------------------------------------------------------------------------

CLEAR: Final[Color] = (0.0, 0.0, 0.0, 0.0)

# --- [MODELS] ---------------------------------------------------------------------------


class Checker(msgspec.Struct, frozen=True, kw_only=True):
    """Transparency checker, cell size in device pixels."""

    primary: Color
    secondary: Color
    cell: int


class HdrDisplay(msgspec.Struct, frozen=True, kw_only=True):
    """Blender 5.4 HDR display capability across the GPU backend, window surface, and scene view transform."""

    gpu_supported: bool
    window_supported: bool
    view_is_hdr: bool

    @property
    def active(self) -> bool:
        """Whether the GPU backend, window surface, and active view transform all output HDR color."""
        return self.gpu_supported and self.window_supported and self.view_is_hdr

    @classmethod
    def read(cls, window: bpy.types.Window | None = None, scene: bpy.types.Scene | None = None) -> Self:
        """Reads HDR capability from `gpu.capabilities.hdr_support_get()`, `Window.support_hdr_color`, and `view_settings.is_hdr`."""
        active_window = window if window is not None else bpy.context.window
        active_scene = scene if scene is not None else bpy.context.scene
        try:
            gpu_supported = gpu.capabilities.hdr_support_get()
        except SystemError:
            gpu_supported = False
        return cls(
            gpu_supported=gpu_supported,
            window_supported=bool(active_window.support_hdr_color) if active_window is not None else False,
            view_is_hdr=bool(active_scene.view_settings.is_hdr) if active_scene is not None else False,
        )


class Metrics(msgspec.Struct, frozen=True, kw_only=True):
    """Interface scale and pixel size with Blender's derived sizes."""

    # --- [STATE]

    scale: float
    pixel_size: int
    preferences: bpy.types.Preferences

    # --- [READS]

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
    def ui(self) -> bpy.types.ThemeUserInterface:
        """Active interface colors and widget roles."""
        return self.preferences.themes[0].user_interface

    @property
    def styles(self) -> bpy.types.ThemeStyle:
        """Active UI font roles for use with the default BLF face."""
        return self.preferences.ui_styles[0]

    def font(self, style: bpy.types.ThemeFontStyle, factor: float = 1.0) -> float:
        """Returns a theme font style's size times `factor` in device pixels."""
        return float(self.scaled(style.points * factor))

    def checker(self) -> Checker:
        """Reads transparency checker."""
        ui = self.ui
        return Checker(primary=display_color(ui.transparent_checker_primary), secondary=display_color(ui.transparent_checker_secondary), cell=ui.transparent_checker_size * self.pixel_size)


class Theme(msgspec.Struct, frozen=True, kw_only=True):
    """Theme colors of one editor region."""

    # --- [STATE]

    space: "rna_enums.SpaceTypeItems"
    region: "rna_enums.RegionTypeItems"
    preferences: bpy.types.Preferences

    # --- [READS]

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
            case _:
                return display_color(self.editor.text)

    @property
    def text_hi(self) -> Color:
        """Highlighted text color."""
        match self.region:
            case "CHANNELS":
                return display_color(self.preferences.themes[0].regions.channels.text_selected)
            case _:
                return display_color(self.editor.text_hi)

    @property
    def back(self) -> Color:
        """Region background display color, opaque unless the region overlaps."""
        theme, space = self.preferences.themes[0], self.editor
        match self.space, self.region:
            case "SEQUENCE_EDITOR", "PREVIEW":
                stored = theme.sequence_editor.preview_back
            case _, "WINDOW" | "PREVIEW":
                stored = space.gradients.high_gradient if isinstance(space, bpy.types.ThemeSpaceGradient) else space.back
            case _, "HEADER" | "FOOTER" | "TOOL_HEADER":
                stored = space.header
            case _, "CHANNELS":
                stored = theme.regions.channels.back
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


def overlaps(preferences: bpy.types.Preferences, space: "rna_enums.SpaceTypeItems", region: "rna_enums.RegionTypeItems") -> bool:
    """Returns whether a region of the editor draws over its window region under the region overlap preference and the 3D View header alpha."""
    match space, region:
        case _, "HUD":
            return True
        case _ if not preferences.system.use_region_overlap:
            return False
        case "VIEW_3D", "HEADER":
            return display_color(preferences.themes[0].view_3d.space.header)[3] < 1.0
        case "NODE_EDITOR", "TOOLS" | "UI" | "ASSET_SHELF" | "ASSET_SHELF_HEADER":
            return True
        case "VIEW_3D" | "IMAGE_EDITOR", "TOOLS" | "UI" | "TOOL_PROPS" | "FOOTER" | "TOOL_HEADER" | "ASSET_SHELF" | "ASSET_SHELF_HEADER":
            return True
        case _:
            return False


def display_color(values: Shade) -> Color:
    """Returns RGB or RGBA as a pure 4-float display RGBA tuple, alpha 1 when absent."""
    match values:
        case mathutils.Color(r=red, g=green, b=blue):
            return (red, green, blue, 1.0)
        case Iterable():
            source: Iterable[object] = values
            channels = tuple(float(channel) for channel in source if isinstance(channel, SupportsFloat))
        case _:
            raise TypeError(values)
    match channels:
        case (red, green, blue):
            return (red, green, blue, 1.0)
        case (red, green, blue, alpha, *_):
            return (red, green, blue, alpha)
        case _:
            raise ValueError(values)


def widget_colors(widget: bpy.types.ThemeWidgetColors, /, *, selected: bool = False, hovered: bool = False) -> tuple[Color, Color, Color]:
    """Returns a native widget role's fill, outline, and text for custom drawing."""
    match selected, hovered:
        case True, _:
            return display_color(widget.inner_sel), display_color(widget.outline_sel), display_color(widget.text_sel)
        case False, False:
            return display_color(widget.inner), display_color(widget.outline), display_color(widget.text)
        case False, True:
            fill, outline, text = map(display_color, (widget.inner, widget.outline, widget.text))
            weights = (0.2126, 0.7152, 0.0722)
            dark = sum(map(math.prod, zip(text[:3], weights, strict=True))) > sum(map(math.prod, zip(fill[:3], weights, strict=True)))
            red, green, blue, alpha = ((rest + active) * 0.5 for rest, active in zip(outline, display_color(widget.outline_sel), strict=True))
            return _hovered(fill, 1.2 if dark else 1.1), (red, green, blue, alpha), _hovered(text, 1.25 if dark else 0.8)


def _hovered(color: Color, factor: float, /) -> Color:
    hue, lightness, saturation = rgb_to_hls(*color[:3])
    return (*hls_to_rgb(hue, min(1.0, lightness * factor), min(1.0, saturation * 1.15)), color[3])


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["CLEAR", "Checker", "Color", "HdrDisplay", "Metrics", "Shade", "Spacing", "Theme", "display_color", "overlaps", "widget_colors"]
