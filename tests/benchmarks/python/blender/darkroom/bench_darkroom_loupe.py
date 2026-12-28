"""Move Darkroom's image-editor loupe over a 4K frame."""

from contextlib import ExitStack
from itertools import cycle

import bpy
from expression import Some
import numpy
from numpy.typing import NDArray
import pytest

from rasm.addons.addon import Addon
from rasm.addons.drawing.canvas import Canvas
from rasm.addons.drawing.framebuffer import pixel_projection, read_pixels
from rasm.addons.drawing.offscreen import Offscreen
from rasm.addons.drawing.overlays import Overlay
from rasm.addons.drawing.state import depth_tested
from rasm.addons.image_editor.viewers import image_rect
from rasm.addons.rectangles import Rect
from rasm.blender_host.plugin import Extension
from rasm.blender_host.windows import Window
from rasm.datablocks.rna.writes import write
from rasm.records.transactions import unwrap
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture
from rasm.testing.outcomes import settled

# --- [BENCHMARKS] -----------------------------------------------------------------------


def test_image_loupe_moved(benchmark: BenchmarkFixture, addon: Addon, extension: Extension, window: Window, monkeypatch: pytest.MonkeyPatch) -> None:
    """Time the cursor overlay's installed lookup and draw with a warm native texture."""
    area, _ = window.area()
    monkeypatch.setattr(area, "type", "IMAGE_EDITOR")
    window.step()
    area, region = window.area("IMAGE_EDITOR")
    space = area.spaces.active
    assert isinstance(space, bpy.types.SpaceImageEditor)
    shown = window.native
    scopes, loupe = extension.module("review.scopes"), extension.module("review.loupe")
    overlay = extension.vendored(Overlay)(area=scopes.IMAGE_AREA, read=lambda metrics: scopes.loupe_read(addon, metrics), draw=loupe.LoupeState.drawn)
    _, draw = overlay.acquired(addon, region="WINDOW")
    switches = settled(scopes.SETTINGS.bound(addon)).struct(shown.screen)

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
        unwrap(write(space, {"image": image}, scope=editor))
        unwrap(write(switches, {"loupe": True, "loupe_zoom": loupe.LoupeZoom.X2.name}, scope=editor))
        with bpy.context.temp_override(window=shown, area=area, region=region):
            bpy.ops.image.view_all(fit_view=True)
        area.tag_redraw()
        window.until(lambda: Canvas.of(area, region).extent.contains(*image_rect(region).center), describe=lambda: (image_rect(region), Canvas.of(area, region).extent))
        visible = Canvas.of(area, region).extent.intersection(image_rect(region)).translated(region.x, region.y)
        positions = tuple((round(x), round(y)) for x, y in (visible.at(0.25, 0.5), visible.at(0.75, 0.5)))
        pointers = cycle(positions)
        surface = Offscreen(width=region.x + region.width, height=region.y + region.height)
        with bpy.context.temp_override(window=shown, area=area, region=region), surface.opened() as target, pixel_projection(settled(target)) as framebuffer, depth_tested("NONE"):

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
