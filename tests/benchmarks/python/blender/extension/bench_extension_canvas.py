"""Redraw a vectorscope over an Image Editor, as every move of the picture under it asks for."""

import msgspec
import numpy
import PyOpenColorIO
import pytest

from rasm.addons.drawing.canvas import Canvas
from rasm.addons.drawing.framebuffer import depth_tested, pixel_projection, read_pixels
from rasm.addons.drawing.offscreen import Offscreen
from rasm.blender_host.windows import Window
from rasm.rasters.color.viewing import DisplayView
from rasm.review.frames import Frame
from rasm.review.scopes import vectorscope
from rasm.testing.arrays import digest_array, synthetic_hdr_grid
from rasm.testing.bench import BenchmarkFixture
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_vectorscope_redrawn(benchmark: BenchmarkFixture, window: Window, monkeypatch: pytest.MonkeyPatch) -> None:
    """Draws the counted scope of one picture again, its trace over the rings."""
    area, _ = window.area()
    monkeypatch.setattr(area, "type", "IMAGE_EDITOR")
    window.step()
    area, region = window.area("IMAGE_EDITOR")
    canvas, config = Canvas.of(area, region), PyOpenColorIO.GetCurrentConfig()
    display = config.getDefaultDisplay()
    frame = settled(Frame.of(config, synthetic_hdr_grid(1080, 1920, channels=4, seed=48)))
    chart = settled(vectorscope(frame, DisplayView(display=display, view=config.getDefaultView(display))))
    rings, bounds = msgspec.structs.replace(chart, geometry=chart.geometry[:-1]), chart.bounds(canvas)
    surface = Offscreen(width=region.width, height=region.height)

    with surface.opened() as target, pixel_projection(settled(target)) as framebuffer, canvas.drawn(), depth_tested("NONE"):

        def clear() -> None:
            framebuffer.clear(color=(0.0, 0.0, 0.0, 0.0))

        def submitted() -> None:
            framebuffer.read_color(0, 0, 1, 1, 4, 0, "UBYTE")

        clear()
        rings.drawn(canvas)
        untraced = settled(read_pixels(bounds))
        drawn = benchmark.pedantic(lambda: chart.drawn(canvas), setup=clear, teardown=submitted, rounds=120, warmup_rounds=4)
        shown = settled(read_pixels(bounds))

    assert drawn is not None
    assert drawn.bounds == bounds
    assert numpy.count_nonzero((shown[..., :3] > untraced[..., :3]).any(axis=-1)) >= 16
    benchmark.extra_info["digest"] = digest_array(shown)
