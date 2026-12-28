"""Redraw the published vectorscope in a Blender Image Editor."""

from collections.abc import Generator

import msgspec
import numpy
import PyOpenColorIO
import pytest

from rasm.blender_host.events import UiPump
from rasm.editors.drawing.canvas import Canvas
from rasm.editors.drawing.framebuffer import pixel_projection, read_pixels
from rasm.editors.drawing.offscreen import Offscreen
from rasm.editors.drawing.state import depth_tested
from rasm.render_sessions.scopes.charts import vectorscope_scope
from rasm.testing.arrays import digest_array, synthetic_hdr_grid
from rasm.testing.bench import BenchmarkFixture
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.blender_ui
def test_vectorscope_redrawn(benchmark: BenchmarkFixture, ui_pump: UiPump, monkeypatch: pytest.MonkeyPatch) -> Generator[float]:
    """Measure cached GPU chart submission during image-editor redraw."""
    area, _ = ui_pump.area()
    monkeypatch.setattr(area, "type", "IMAGE_EDITOR")
    yield from ui_pump.step()
    area, region = ui_pump.area("IMAGE_EDITOR")
    canvas = Canvas.of(area, region)
    plate = synthetic_hdr_grid(1080, 1920, channels=4, seed=48)
    chart = settled(vectorscope_scope(PyOpenColorIO.GetCurrentConfig(), canvas.metrics, plate))
    graticule = msgspec.structs.replace(chart, geometry=chart.geometry[:-1])
    surface = Offscreen(width=region.width, height=region.height)
    bounds = chart.bounds(canvas)

    with surface.opened() as target, pixel_projection(settled(target)) as framebuffer, canvas.drawn(), depth_tested("NONE"):

        def clear() -> None:
            framebuffer.clear(color=(0.0, 0.0, 0.0, 0.0))

        def submitted() -> None:
            framebuffer.read_color(0, 0, 1, 1, 4, 0, "UBYTE")

        clear()
        graticule.drawn(canvas)
        grid = settled(read_pixels(bounds))
        frame = benchmark.pedantic(lambda: chart.drawn(canvas), setup=clear, teardown=submitted, rounds=120, warmup_rounds=4)
        paint = settled(read_pixels(bounds))

    assert frame is not None
    assert frame.bounds == bounds
    assert numpy.count_nonzero(numpy.any(paint[..., :3] > grid[..., :3], axis=-1)) >= 16
    benchmark.extra_info["digest"] = digest_array(paint)
