"""Staged EEVEE renders and composited viewport redraws on the same turntable."""

from collections.abc import Callable, Generator
from functools import partial
from time import perf_counter_ns

import bpy
import numpy
from numpy.typing import NDArray
import pytest

from rasm.blender.render.sessions.planning import ranged
from rasm.blender.ui.drawing.canvas import Canvas
from rasm.blender.ui.drawing.offscreen import window_screenshot
from rasm.blender.ui.screens.projection import camera_frame
from rasm.blender_host.bench.scenes import build_turntable_scene
from rasm.blender_host.events import UiPump
from rasm.blender_host.pixels import assert_non_black
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture
from rasm.testing.outcomes import settled


@pytest.mark.parametrize("width,height", [pytest.param(1920, 1080, id="size=1920x1080"), pytest.param(3840, 2160, id="size=3840x2160")])
def test_eevee_offscreen(
    benchmark: BenchmarkFixture,
    camera_scene: bpy.types.Scene,
    capture_exr: Callable[[], NDArray[numpy.float32]],
    studio_grade: Callable[[], tuple[bpy.types.SceneCompositorEffect, ...]],
    render_studio: Callable[[], frozenset[str]],
    width: int,
    height: int,
) -> None:
    """Render a warmed turntable sweep through Darkroom's staged EEVEE renderer."""
    build_turntable_scene(camera_scene, object_count=200, frame_count=12)
    render = camera_scene.render
    render.engine = "BLENDER_EEVEE"
    render.resolution_x, render.resolution_y, render.resolution_percentage = width, height, 100
    studio_grade()
    frames = ranged(camera_scene).numbers
    for frame in frames[:2]:
        camera_scene.frame_set(frame)
        render_studio()
    turn = iter(frames)

    def advance() -> None:
        camera_scene.frame_set(next(turn))

    assert benchmark.pedantic(render_studio, setup=advance, rounds=len(frames)) == {"FINISHED"}
    pixels = capture_exr()
    assert_non_black(pixels, label=f"eevee-{width}x{height}")
    benchmark.extra_info["digest"] = digest_array(pixels)


@pytest.mark.blender_ui
def test_eevee_viewport(
    benchmark: BenchmarkFixture, camera_scene: bpy.types.Scene, ui_pump: UiPump, studio_grade: Callable[[], tuple[bpy.types.SceneCompositorEffect, ...]], monkeypatch: pytest.MonkeyPatch
) -> Generator[float]:
    """Measure advancing and redrawing a frame in the composited viewport."""
    warmup, redraws = 10, 120
    build_turntable_scene(camera_scene, object_count=200, frame_count=warmup + redraws)
    camera_scene.render.engine = "BLENDER_EEVEE"
    for entry in studio_grade():
        entry.enable_for_preview = True
    area, region = ui_pump.area()
    space = area.spaces.active
    assert isinstance(space, bpy.types.SpaceView3D)
    assert space.region_3d is not None
    override = partial(bpy.context.temp_override, window=ui_pump.window, area=area, region=region)
    monkeypatch.setattr(space.overlay, "show_overlays", False)
    monkeypatch.setattr(space.region_3d, "view_perspective", "CAMERA")
    started = perf_counter_ns()
    monkeypatch.setattr(space.shading, "use_compositor", "ALWAYS")
    monkeypatch.setattr(space.shading, "type", "RENDERED")
    yield from ui_pump.step(2)
    yield from ui_pump.wait_shader_compilation()
    shader_settle = perf_counter_ns() - started

    def draw(frame: int, /) -> None:
        camera_scene.frame_set(frame)
        with override():
            bpy.ops.wm.redraw_timer(type="DRAW_WIN_SWAP", iterations=1)

    frames = ranged(camera_scene).numbers
    for frame in frames[:warmup]:
        draw(frame)
        yield from ui_pump.step()
        yield from ui_pump.wait_shader_compilation()
    measured = frames[warmup:]
    scheduled = iter(measured)
    benchmark.pedantic(lambda: draw(next(scheduled)), rounds=len(measured))
    assert not bpy.app.is_job_running("SHADER_COMPILATION")

    frame = camera_frame(camera_scene, region, space.region_3d, Canvas.of(area, region).extent, space=space).value
    x, y, width, height = frame.translated(region.x, region.y).pixels

    def capture() -> NDArray[numpy.uint8]:
        draw(measured[len(measured) // 2])
        return numpy.asarray(settled(window_screenshot(ui_pump.window, region=((x, y), (x + width, y + height)))))[::-1]

    composited = capture()
    space.shading.use_compositor = "DISABLED"
    yield from ui_pump.step()
    yield from ui_pump.wait_shader_compilation()
    assert not numpy.array_equal(composited, capture())
    benchmark.extra_info.update(digest=digest_array(composited), viewport_initial_shader_settle_ns=shader_settle, viewport_size=composited.shape[:2][::-1])
