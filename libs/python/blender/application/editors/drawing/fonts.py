"""Set Blender font size, anchoring, and styling for region-pixel text."""

from collections.abc import Generator
from contextlib import contextmanager
from enum import Enum
from functools import partial
from types import MappingProxyType
from typing import Final, Self

import blf
import bpy
from expression import NOTHING, Option, Some
from expression.collections import seq
import msgspec

from rasm.datablocks.rna.descriptors import Descriptor
from rasm.editors.drawing.rectangles import Rect
from rasm.editors.resources.theme import Color, display_color, Metrics

# --- [VALUES] ---------------------------------------------------------------------------

SHADOW_LEVELS: Final = MappingProxyType({item.identifier: item.value for item in Descriptor.of(bpy.types.ThemeUserInterface, ("text_shadow_type",), bpy.types.EnumProperty).prop.enum_items_static})

# --- [TYPES] ----------------------------------------------------------------------------


class Align(Enum):
    """Label width fraction before its anchor."""

    START = 0.0
    CENTER = 0.5
    END = 1.0


class Shadow(msgspec.Struct, frozen=True, kw_only=True):
    """Text shadow with the offset in device pixels and a level accepted by `blf.shadow`."""

    color: Color
    offset: tuple[float, float]
    level: int = 0

    @classmethod
    def of(cls, metrics: Metrics) -> Option[Self]:
        """Reads the active interface theme's text shadow and scales its offset like Blender."""
        ui = metrics.theme.user_interface
        match SHADOW_LEVELS[ui.text_shadow_type]:
            case 0:
                return NOTHING
            case level:
                dx, dy = ui.text_shadow_offset
                return Some(cls(level=level, color=display_color(ui.text_shadow_color), offset=(int(metrics.scaled(dx)), int(metrics.scaled(dy)))))


class FontStyle(msgspec.Struct, frozen=True, kw_only=True):
    """Text size in device pixels or a theme font style's. A theme font inherits the interface shadow unless an explicit override is supplied."""

    size: float | bpy.types.ThemeFontStyle
    align: Align = Align.START
    shadow: Option[Option[Shadow]] = NOTHING
    font: int = 0
    wrap: Option[float] = NOTHING
    clip: Option[Rect] = NOTHING
    rotation: float = 0.0
    monochrome: bool = False
    fallback: bool = True


# --- [OPERATIONS] -----------------------------------------------------------------------


@contextmanager
def typeset(metrics: Metrics, style: FontStyle) -> Generator[None]:
    """Sets font size and enables the requested text options for the drawing scope."""
    font, size, wrap, clip, rotation = style.font, style.size, style.wrap, style.clip, style.rotation
    match size:
        case bpy.types.ThemeFontStyle():
            height, shadow = metrics.font(size), style.shadow.default_with(partial(Shadow.of, metrics))
        case _:
            height, shadow = size, style.shadow.default_value(NOTHING)
    blf.size(font, height)

    def shaded(shade: Shadow) -> None:
        blf.shadow(font, shade.level, *shade.color)
        x, y = shade.offset
        blf.shadow_offset(font, round(x), round(y))

    seq.iter(shaded)(shadow.to_list())
    seq.iter(lambda width: blf.word_wrap(font, round(width)))(wrap.to_list())
    seq.iter(lambda bounds: blf.clipping(font, bounds.x, bounds.y, bounds.right, bounds.top))(clip.to_list())
    blf.rotation(font, rotation)
    options = (
        (blf.SHADOW, shadow.is_some()),
        (blf.WORD_WRAP, wrap.is_some()),
        (blf.CLIPPING, clip.is_some()),
        (blf.ROTATION, rotation != 0.0),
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

__all__ = ["Align", "FontStyle", "Shadow"]
