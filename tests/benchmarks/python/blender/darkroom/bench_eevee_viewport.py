"""EEVEE animation with the Darkroom viewport compositor and deferred shader barriers."""

from collections.abc import Generator
from pathlib import Path
from time import perf_counter

import bpy
import gpu
import numpy as np
import numpy.typing as npt
import pytest
from tests.benchmarks.python.blender.darkroom.conftest import DarkroomHost

from rasm.blender_host.bench.cycles_log import merge_metrics
from rasm.blender_host.bench.scenes import build_turntable_scene
from rasm.blender_host.plugin import UiPump
from rasm.testing.arrays import digest_array

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("release_benchmark_data")

_WARMUP_FRAMES = 10
_MEASURED_FRAMES = 120
_DROP_THRESHOLD_MS = 16.67

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.blender_ui
def test_bench_eevee_viewport_turntable(darkroom: DarkroomHost, camera_scene: bpy.types.Scene, ui_pump: UiPump, blender_artifacts: Path) -> Generator[float]:
    """Measures displayed animation frame intervals, never timing an outstanding shader job."""
    build_turntable_scene(camera_scene, object_count=200, frame_count=_WARMUP_FRAMES + _MEASURED_FRAMES)
    camera_scene.render.engine = "BLENDER_EEVEE"
    camera_scene.sync_mode = "NONE"
    camera_scene.render.fps = 1000
    camera_scene.render.compositor_device = "GPU"
    for effect in (darkroom.catalog.exposure, darkroom.catalog.glare, darkroom.catalog.primary):
        entry = darkroom.place(camera_scene, effect)
        entry.enable_for_preview = True

    area, region = ui_pump.area()
    space = area.spaces.active
    assert isinstance(space, bpy.types.SpaceView3D)
    space.overlay.show_overlays = False
    shader_started = perf_counter()
    space.shading.type = "RENDERED"
    space.shading.use_compositor = "ALWAYS"
    region_view = space.region_3d
    assert region_view is not None
    region_view.view_perspective = "CAMERA"
    yield from ui_pump.step(2)

    def draw(frame: int) -> float:
        started = perf_counter()
        camera_scene.frame_set(frame)
        with bpy.context.temp_override(window=ui_pump.window, area=area, region=region):
            assert bpy.ops.wm.redraw_timer(type="DRAW_WIN_SWAP", iterations=1) == {"FINISHED"}
        return (perf_counter() - started) * 1000.0

    yield from ui_pump.wait_shader_compilation()
    shader_compile_s = perf_counter() - shader_started
    for frame in range(1, _WARMUP_FRAMES + 1):
        draw(frame)
        shader_started = perf_counter()
        yield from ui_pump.step()
        yield from ui_pump.wait_shader_compilation()
        shader_compile_s += perf_counter() - shader_started

    samples: list[float] = []
    for frame in range(_WARMUP_FRAMES + 1, _WARMUP_FRAMES + _MEASURED_FRAMES + 1):
        assert not bpy.app.is_job_running("SHADER_COMPILATION")
        samples.append(draw(frame))
        yield from ui_pump.step()
        assert not bpy.app.is_job_running("SHADER_COMPILATION")

    framebuffer: npt.NDArray[np.uint8] | None = None

    def capture() -> None:
        nonlocal framebuffer
        if framebuffer is None and bpy.context.area == area and bpy.context.region == region:
            x, y, width, height = gpu.state.viewport_get()
            buffer = gpu.state.active_framebuffer_get().read_color(x, y, width, height, 4, 0, "UBYTE")
            framebuffer = np.asarray(buffer.to_list(), dtype=np.uint8).reshape(height, width, 4)

    handler = bpy.types.SpaceView3D.draw_handler_add(capture, (), "WINDOW", "POST_PIXEL")
    try:
        area.tag_redraw()
        yield from ui_pump.until(lambda: framebuffer is not None)
    finally:
        bpy.types.SpaceView3D.draw_handler_remove(handler, "WINDOW")
    assert framebuffer is not None
    assert float(np.std(framebuffer[..., :3])) > 0.0

    p50, p90, p99 = map(float, np.percentile(samples, (50, 90, 99)))
    merge_metrics(
        blender_artifacts.parent,
        "eevee_viewport",
        {
            "frame_ms": samples,
            "p50_ms": p50,
            "p90_ms": p90,
            "p99_ms": p99,
            "dropped_frame_ratio": sum(value > _DROP_THRESHOLD_MS for value in samples) / len(samples),
            "shader_compile_s": shader_compile_s,
            "digest": digest_array(framebuffer),
        },
    )
