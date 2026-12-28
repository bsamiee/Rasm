"""Move Darkroom's image-editor loupe over a 4K frame."""

from collections.abc import Generator
from contextlib import ExitStack
from itertools import cycle

import bpy
from expression import Some
import numpy
from numpy.typing import NDArray
import pytest

from rasm.addons.lifecycle.identity import Identity
from rasm.blender_host.events import UiPump
from rasm.blender_host.plugin import Installed
from rasm.datablocks.snapshots.restoration import temporary
from rasm.editors.drawing.canvas import Canvas
from rasm.editors.drawing.framebuffer import pixel_projection, read_pixels
from rasm.editors.drawing.offscreen import Offscreen
from rasm.editors.drawing.overlays import Overlay
from rasm.editors.drawing.state import depth_tested
from rasm.editors.image_editor.viewers import image_rect
from rasm.editors.rectangles import Rect
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.blender_ui
def test_image_loupe_moved(benchmark: BenchmarkFixture, identity: Identity, installed: Installed, ui_pump: UiPump, monkeypatch: pytest.MonkeyPatch) -> Generator[float]:
    """Time the cursor overlay's installed lookup and draw with a warm native texture."""
    area, _ = ui_pump.area()
    monkeypatch.setattr(area, "type", "IMAGE_EDITOR")
    yield from ui_pump.step()
    area, region = ui_pump.area("IMAGE_EDITOR")
    space = area.spaces.active
    assert isinstance(space, bpy.types.SpaceImageEditor)
    window = ui_pump.window
    results = installed("review.results")
    viewer = installed("review.viewer")
    overlay = installed.symbol(Overlay)(area=results.IMAGE_AREA, read=lambda metrics: results.FrameCharts.loupe_read(identity, metrics), draw=viewer.LoupeState.drawn)
    _, draw = overlay.acquired(identity, region="WINDOW")
    switches = settled(results.FrameCharts.switches.bound(identity)).struct(window.screen)

    width, height = 3840, 2160
    colors = ((0.125, 0.25, 0.5), (0.75, 0.375, 0.125))
    plate = numpy.ones((height, width, 4), dtype=numpy.float32)
    plate[:, : width // 2, :3] = colors[0]
    plate[:, width // 2 :, :3] = colors[1]
    with ExitStack() as editor:
        image = bpy.data.images.new("Loupe Preview", width, height, alpha=True, float_buffer=True, is_data=True)
        editor.callback(bpy.data.images.remove, image)
        image.pixels.foreach_set(memoryview(plate.ravel()))
        del plate
        image.update()
        temporary(editor, space, image=image)
        temporary(editor, switches, loupe=True, loupe_zoom=viewer.LoupeZoom.X2.name)
        with bpy.context.temp_override(window=window, area=area, region=region):
            bpy.ops.image.view_all(fit_view=True)
        area.tag_redraw()
        yield from ui_pump.until(lambda: Canvas.of(area, region).extent.contains(*image_rect(region).center), describe=lambda: (image_rect(region), Canvas.of(area, region).extent))
        visible = Canvas.of(area, region).extent.intersection(image_rect(region)).translated(region.x, region.y)
        positions = tuple((round(x), round(y)) for x, y in (visible.at(0.25, 0.5), visible.at(0.75, 0.5)))
        pointers = cycle(positions)
        surface = Offscreen(width=region.x + region.width, height=region.y + region.height)
        with bpy.context.temp_override(window=window, area=area, region=region), surface.opened() as target, pixel_projection(settled(target)) as framebuffer, depth_tested("NONE"):

            def prepare() -> tuple[tuple[object, ...], dict[str, object]]:
                framebuffer.clear(color=(0.0, 0.0, 0.0, 0.0))
                return (Some(next(pointers)),), {}

            def submitted(_pointer: object, /) -> None:
                framebuffer.read_color(0, 0, 1, 1, 4, 0, "UBYTE")

            def sample(point: tuple[int, int]) -> NDArray[numpy.float32]:
                framebuffer.clear(color=(0.0, 0.0, 0.0, 0.0))
                draw(Some(point))
                return settled(read_pixels(Rect(x=point[0] - 1, y=point[1] - 1, width=3.0, height=3.0)))

            benchmark.pedantic(draw, setup=prepare, teardown=submitted, rounds=120, warmup_rounds=4)
            sampled = numpy.stack(tuple(map(sample, positions)))

    numpy.testing.assert_allclose(sampled.mean(axis=(1, 2)), ((*colors[0], 1.0), (*colors[1], 1.0)), rtol=0.0, atol=1.0 / 255)
    benchmark.extra_info["digest"] = digest_array(sampled)
