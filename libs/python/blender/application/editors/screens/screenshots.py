"""Capture native window pixels."""

from functools import partial

import bpy
from rasm.editors.drawing.rectangles import Rect

from rasm.datablocks.errors import bpy_call
from rasm.records.faults import Outcome, typed

# --- [TYPES] ----------------------------------------------------------------------------

type ScreenRegion = tuple[tuple[int, int], tuple[int, int]]

# --- [OPERATIONS] -----------------------------------------------------------------------


def window_screenshot(window: bpy.types.Window, *, region: ScreenRegion | Rect | None = None, use_alpha: bool = False) -> Outcome[memoryview]:
    """Captures a read-only bottom-first RGBA byte view from a window or pixel rectangle."""
    if isinstance(region, Rect):
        x, y, width, height = region.pixels
        region = (x, y), (x + width, y + height)
    return bpy_call(window, window.screenshot, region=region, use_alpha=use_alpha).bind(partial(typed, memoryview, window))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ScreenRegion", "window_screenshot"]
