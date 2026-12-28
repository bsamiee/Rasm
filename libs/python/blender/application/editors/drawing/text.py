"""Text sizes, fonts and shadows."""

from collections.abc import Generator
from contextlib import contextmanager
from types import MappingProxyType
from typing import Final, Self

import blf
import bpy
import msgspec

from rasm.datablocks.rna.descriptors import Descriptor
from rasm.editors.rectangles import Rect
from rasm.editors.theme import Color, display_color, Metrics

# --- [VALUES] ---------------------------------------------------------------------------

_SHADOW_LEVELS: Final = MappingProxyType({item.identifier: item.value for item in Descriptor.of(bpy.types.ThemeUserInterface, ("text_shadow_type",), bpy.types.EnumProperty).prop.enum_items_static})

# --- [TYPES] ----------------------------------------------------------------------------


class Shadow(msgspec.Struct, frozen=True, kw_only=True):
    """Text shadow with the offset in device pixels and a level accepted by `blf.shadow`."""

    color: Color
    offset: tuple[float, float]
    level: int = 0

    @classmethod
    def of(cls, metrics: Metrics) -> Self | None:
        """Reads the shadow the theme gives interface text, absent when it gives none."""
        ui = metrics.theme.user_interface
        match _SHADOW_LEVELS[ui.text_shadow_type]:
            case 0:
                return None
            case level:
                across, up = ui.text_shadow_offset
                return cls(level=level, color=display_color(ui.text_shadow_color), offset=(int(metrics.scaled(across)), int(metrics.scaled(up))))


class TextStyle(msgspec.Struct, frozen=True, kw_only=True):
    """How text is set. The size is the interface's widget text, another of the theme's font styles, or a number of device pixels.

    Text in a theme size takes the theme's shadow unless `shadow` states one or `None`.
    """

    size: float | bpy.types.ThemeFontStyle | None = None
    shadow: Shadow | msgspec.UnsetType | None = msgspec.UNSET
    font: int = 0
    wrap: float | None = None
    clip: Rect | None = None
    rotation: float = 0.0
    monochrome: bool = False
    fallback: bool = True


WIDGET_TEXT: Final = TextStyle()

# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def typeset(metrics: Metrics, style: TextStyle) -> Generator[None]:
    """Sets the font size and options of a style for the scope."""
    font, wrap, clip = style.font, style.wrap, style.clip
    size = metrics.styles.widget if style.size is None else style.size
    themed = isinstance(size, bpy.types.ThemeFontStyle)
    shadow = style.shadow if style.shadow is not msgspec.UNSET else Shadow.of(metrics) if themed else None
    blf.size(font, metrics.font(size) if themed else size)
    if shadow is not None:
        across, up = shadow.offset
        blf.shadow(font, shadow.level, *shadow.color)
        blf.shadow_offset(font, round(across), round(up))
    if wrap is not None:
        blf.word_wrap(font, round(wrap))
    if clip is not None:
        blf.clipping(font, clip.x, clip.y, clip.right, clip.top)
    blf.rotation(font, style.rotation)
    options = (
        (blf.SHADOW, shadow is not None),
        (blf.WORD_WRAP, wrap is not None),
        (blf.CLIPPING, clip is not None),
        (blf.ROTATION, style.rotation != 0.0),
        (blf.MONOCHROME, style.monochrome),
        (blf.NO_FALLBACK, not style.fallback),
    )
    flags = sum(flag for flag, enabled in options if enabled)
    blf.enable(font, flags)
    try:
        yield
    finally:
        blf.disable(font, flags)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Shadow", "TextStyle"]
