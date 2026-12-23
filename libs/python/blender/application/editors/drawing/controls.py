"""Describe rounded geometry and the state of painted native-themed controls."""

import bpy
import msgspec

from rasm.editors.drawing.rectangles import Rect
from rasm.editors.resources.theme import Color

# --- [TYPES] ----------------------------------------------------------------------------


class RoundedRect(msgspec.Struct, frozen=True, kw_only=True):
    """One rounded rectangle with its corner radius and outline in device pixels."""

    rect: Rect
    fill: Color
    edge: Color
    radius: float
    edge_width: float = 1.0
    top: Color | None = None


class Control(msgspec.Struct, frozen=True, kw_only=True):
    """A canvas control with a live Blender widget role and caller-owned interaction state."""

    rect: Rect
    text: str
    role: bpy.types.ThemeWidgetColors
    selected: bool = False
    hovered: bool = False


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Control", "RoundedRect"]
