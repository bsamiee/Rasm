"""Staged EEVEE renders and composited viewport animation on the same turntable."""

from collections.abc import Callable, Generator
from functools import partial
from itertools import cycle
from time import perf_counter_ns

import bpy
from expression.collections import seq
import gpu
import numpy
from numpy.typing import NDArray
import pytest

from rasm.blender.ui.drawing.handlers import draw_handler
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
    render.image_settings.file_format = "OPEN_EXR"
    studio_grade()
    frames = range(camera_scene.frame_start, camera_scene.frame_end + 1)
    turn = cycle(frames)

    def advance() -> None:
        camera_scene.frame_set(next(turn))

    assert benchmark.pedantic(render_studio, setup=advance, rounds=len(frames), warmup_rounds=2) == {"FINISHED"}
    pixels = capture_exr()
    assert_non_black(pixels, label=f"eevee-{width}x{height}")
    benchmark.extra_info.update(digest=digest_array(pixels), frame=camera_scene.frame_current, resolution=(width, height))


@pytest.mark.blender_ui
def test_eevee_viewport(
    benchmark: BenchmarkFixture, camera_scene: bpy.types.Scene, ui_pump: UiPump, studio_grade: Callable[[], tuple[bpy.types.SceneCompositorEffect, ...]], monkeypatch: pytest.MonkeyPatch
) -> Generator[float]:
    """Measure window redraw and observe native playback in the composited viewport."""
    warmup, redraws = 10, 120
    build_turntable_scene(camera_scene, object_count=200, frame_count=warmup + redraws)
    camera_scene.render.engine = "BLENDER_EEVEE"
    seq.iter(lambda entry: setattr(entry, "enable_for_preview", True))(studio_grade())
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

    frames = iter(range(camera_scene.frame_start, camera_scene.frame_end + 1))
    for _ in range(warmup):
        draw(next(frames))
        yield from ui_pump.step()
        yield from ui_pump.wait_shader_compilation()
    benchmark.pedantic(lambda: draw(next(frames)), rounds=redraws)
    assert not bpy.app.is_job_running("SHADER_COMPILATION")

    camera_scene.frame_set(camera_scene.frame_start)
    camera_scene.sync_mode = "NONE"
    camera_scene.render.fps, camera_scene.render.fps_base = 1000, 1.0
    playback: list[tuple[int, int]] = []

    def record(scene: bpy.types.Scene) -> None:
        match scene:
            case current if current == camera_scene:
                playback.append((current.frame_current, perf_counter_ns()))
            case _:
                pass

    bpy.app.handlers.frame_change_post.append(record)
    try:
        with override():
            assert bpy.ops.screen.animation_play() == {"FINISHED"}
        yield from ui_pump.until(lambda: len(playback) > 30, timeout=30.0)
    finally:
        with override():
            bpy.ops.screen.animation_cancel(restore_frame=False)
        bpy.app.handlers.frame_change_post.remove(record)

    def capture() -> NDArray[numpy.uint8]:
        planes: list[NDArray[numpy.uint8]] = []

        def read() -> None:
            match bpy.context.region:
                case current if current == region and not planes:
                    bounds = gpu.state.viewport_get()
                    pixels = gpu.state.active_framebuffer_get().read_color(*bounds, 4, 0, "UBYTE")
                    planes.append(numpy.asarray(pixels, dtype=numpy.uint8, copy=False))
                case _:
                    pass

        with draw_handler(bpy.types.SpaceView3D, read, "WINDOW", "POST_PIXEL") as handler:
            settled(handler)
            draw((camera_scene.frame_start + camera_scene.frame_end) // 2)
        return planes[0]

    composited = capture()
    space.shading.use_compositor = "DISABLED"
    assert not numpy.array_equal(composited, capture())
    origin = playback[0][1]
    benchmark.extra_info.update(
        digest=digest_array(composited),
        viewport_initial_shader_settle_ns=shader_settle,
        viewport_playback_frame_ns=(playback[-1][1] - origin) / (len(playback) - 1),
        viewport_playback=tuple((frame, instant - origin) for frame, instant in playback),
        viewport_size=(region.width, region.height),
    )
