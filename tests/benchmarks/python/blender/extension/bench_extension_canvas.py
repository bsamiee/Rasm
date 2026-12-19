"""Overlay drawing of `rasm.blender.ui` per redraw of a 3D View in `-c viewport`: framed labels a registered overlay draws through its region callback."""

from collections import abc
import math

import bpy
from expression import Ok, Some
from expression.collections import seq
import numpy
from numpy.typing import NDArray
import pytest

from rasm.blender.ui.drawing.canvas import Canvas, captured, FontStyle, Rect
from rasm.blender.ui.drawing.handlers import draw_handler, Drawing, DrawingPart, Overlay
from rasm.blender.ui.screens.areas import AreaQuery
from rasm.blender_host.events import UiPump
from rasm.blender_host.plugin import Registered
from rasm.blender_host.telemetry import datablock_counts
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture
from rasm.testing.outcomes import settled

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.blender_ui

_STYLE = FontStyle(size=12.0)

# --- [OPERATIONS] -----------------------------------------------------------------------


def _painted(labels: int, canvas: Canvas, /) -> None:
    """Draws `labels` framed labels in a grid over the canvas extent."""
    extent = canvas.extent
    columns = max(1, math.isqrt(labels))
    width, height = extent.width / columns, extent.height / -(-labels // columns)

    def paint(index: int) -> None:
        row, column = divmod(index, columns)
        box = Rect(x=extent.x + column * width + 2.0, y=extent.y + row * height + 2.0, width=width - 4.0, height=height - 4.0)
        canvas.frame(box, (0.1, 0.1, 0.1, 0.8), (0.9, 0.9, 0.9, 1.0), 4.0)
        canvas.label(f"label {index:03d}", (box.x + 4.0, box.y + 4.0), (1.0, 1.0, 1.0, 1.0), _STYLE)

    seq.iter(paint)(range(labels))


def _drawn(benchmark: BenchmarkFixture, registered: Registered, ui_pump: UiPump, labels: int, /) -> abc.Generator[float]:
    """Times one window redraw per round with the overlay registered, reading the region back before registration and after the rounds."""
    area, region = ui_pump.area()
    space = area.spaces.active
    assert isinstance(space, bpy.types.SpaceView3D)
    space.overlay.show_overlays = False
    planes: list[NDArray[numpy.float32]] = []

    def capture() -> None:
        match bpy.context.region:
            case current if current == region:
                planes.append(settled(captured(Canvas.of(area, region).extent)))
            case _:
                pass

    def redrawn() -> abc.Set[str]:
        with bpy.context.temp_override(window=ui_pump.window, area=area, region=region):
            return bpy.ops.wm.redraw_timer(type="DRAW_WIN_SWAP", iterations=1)

    def sampled() -> None:
        with draw_handler(bpy.types.SpaceView3D, capture, "WINDOW", "POST_PIXEL") as held:
            settled(held)
            redrawn()

    sampled()
    registered((Overlay(drawing=Drawing(area=AreaQuery(space=bpy.types.SpaceView3D), part=DrawingPart(read=lambda _: Ok(Some(labels)), drawn=_painted)), respect_overlays=False),))
    yield from ui_pump.step(2)
    before = datablock_counts()
    assert benchmark.pedantic(redrawn, rounds=30, warmup_rounds=3) == {"FINISHED"}
    sampled()
    blank, drawn = planes
    assert drawn.shape == blank.shape
    assert not numpy.array_equal(drawn, blank)
    assert datablock_counts() == before
    benchmark.extra_info["digest"] = digest_array(drawn)


# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_overlay_drawn_16_labels(benchmark: BenchmarkFixture, registered: Registered, ui_pump: UiPump) -> abc.Generator[float]:
    """Measures a redraw of a 3D View under an overlay of 16 framed labels."""
    yield from _drawn(benchmark, registered, ui_pump, 16)


def test_overlay_drawn_256_labels(benchmark: BenchmarkFixture, registered: Registered, ui_pump: UiPump) -> abc.Generator[float]:
    """Measures a redraw of a 3D View under an overlay of 256 framed labels."""
    yield from _drawn(benchmark, registered, ui_pump, 256)
