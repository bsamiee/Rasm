"""Capture native window pixels."""

from functools import partial

import bpy

from rasm.datablocks.errors import attempt
from rasm.records.faults import Outcome, typed

type ScreenRegion = tuple[tuple[int, int], tuple[int, int]]


def window_screenshot(window: bpy.types.Window, *, region: ScreenRegion | None = None, use_alpha: bool = False) -> Outcome[memoryview]:
    """Captures a read-only `(H, W, 4)` uint8 view with the bottom row first."""
    return attempt(window, window.screenshot, region=region, use_alpha=use_alpha).bind(partial(typed, memoryview, window))


__all__ = ["ScreenRegion", "window_screenshot"]
