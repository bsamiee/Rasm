"""Overlay drawing per redraw of a 3D View in `-c viewport`: framed labels a registered overlay draws through its region callback."""

from collections import abc
import math

import bpy
from expression import Ok, Some
from expression.collections import seq
import numpy
from numpy.typing import NDArray
import pytest

from rasm.blender_host.events import UiPump
from rasm.blender_host.plugin import Registered
from rasm.blender_host.telemetry import datablock_counts
from rasm.editors.drawing.canvas import Canvas
from rasm.editors.drawing.fonts import FontStyle
from rasm.editors.drawing.framebuffer import captured
from rasm.editors.drawing.handlers import draw_handler, Overlay
from rasm.editors.drawing.rectangles import Rect
from rasm.editors.screens.areas import AreaQuery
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


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("labels", [pytest.param(16, id="labels=16"), pytest.param(256, id="labels=256")])
def test_overlay_drawn(benchmark: BenchmarkFixture, registered: Registered, ui_pump: UiPump, monkeypatch: pytest.MonkeyPatch, labels: int) -> abc.Generator[float]:
    """Times one window redraw per round with the overlay registered, reading the region back before registration and after the rounds."""
    area, region = ui_pump.area()
    space = area.spaces.active
    assert isinstance(space, bpy.types.SpaceView3D)
    monkeypatch.setattr(space.overlay, "show_overlays", False)

    def redrawn() -> abc.Set[str]:
        with bpy.context.temp_override(window=ui_pump.window, area=area, region=region):
            return bpy.ops.wm.redraw_timer(type="DRAW_WIN_SWAP", iterations=1)

    def sampled() -> NDArray[numpy.float32]:
        planes: list[NDArray[numpy.float32]] = []

        def capture() -> None:
            if bpy.context.region == region and not planes:
                planes.append(settled(captured(Canvas.of(area, region).extent)))

        with draw_handler(bpy.types.SpaceView3D, capture, "WINDOW", "POST_PIXEL") as held:
            settled(held)
            redrawn()
        return planes[0]

    blank = sampled()
    registered((Overlay(area=AreaQuery(space=bpy.types.SpaceView3D), read=lambda _: Ok(Some(labels)), drawn=_painted, respect_overlays=False),))
    yield from ui_pump.step(2)
    before = datablock_counts()
    assert benchmark.pedantic(redrawn, rounds=30, warmup_rounds=3) == {"FINISHED"}
    drawn = sampled()
    assert drawn.shape == blank.shape
    assert not numpy.array_equal(drawn, blank)
    assert datablock_counts() == before
    benchmark.extra_info["digest"] = digest_array(drawn)
