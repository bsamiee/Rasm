"""EEVEE turntables through Darkroom: the staged final render of a graded frame at HD and UHD in `bench`, and the rendered viewport redrawn through the Darkroom viewport compositor per frame in `-c viewport`."""

from collections.abc import Callable, Generator
from contextlib import ExitStack
from itertools import chain, cycle
from pathlib import Path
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
from rasm.blender_host.pixels import assert_non_black, read_exr
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture
from rasm.testing.outcomes import settled

# --- [CONSTANTS] ------------------------------------------------------------------------

OBJECTS = 200
TURNTABLE = 12
WARMUP = 10
MEASURED = 120
SIZES = (pytest.param(1920, 1080, id="size=1920x1080"), pytest.param(3840, 2160, id="size=3840x2160"))

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("width,height", SIZES)
def test_eevee_offscreen(
    benchmark: BenchmarkFixture,
    camera_scene: bpy.types.Scene,
    blender_artifacts: Path,
    studio_grade: Callable[[], tuple[bpy.types.SceneCompositorEffect, ...]],
    render_studio: Callable[[], frozenset[str]],
    width: int,
    height: int,
) -> None:
    """Measures a Darkroom EEVEE turntable render after two warmup renders compile the scene's shaders, with EXR readback outside the rounds."""
    build_turntable_scene(camera_scene, object_count=OBJECTS, frame_count=TURNTABLE)
    camera_scene.render.engine = "BLENDER_EEVEE"
    camera_scene.render.resolution_x, camera_scene.render.resolution_y = width, height
    camera_scene.render.resolution_percentage = 100
    camera_scene.render.image_settings.file_format = "OPEN_EXR"
    studio_grade()
    frames = range(camera_scene.frame_start, camera_scene.frame_end + 1)
    turn = cycle(frames)

    def advanced() -> None:
        camera_scene.frame_set(next(turn))

    assert benchmark.pedantic(render_studio, setup=advanced, rounds=len(frames), warmup_rounds=2) == {"FINISHED"}
    output = blender_artifacts / f"eevee_{width}x{height}.exr"
    next(image for image in bpy.data.images if image.type == "RENDER_RESULT").save_render(str(output), scene=camera_scene)
    pixels = read_exr(output)
    assert pixels.shape[:2] == (height, width)
    assert_non_black(pixels, label=f"eevee-{width}x{height}")
    benchmark.extra_info["digest"] = digest_array(pixels)


@pytest.mark.blender_ui
def test_eevee_viewport(benchmark: BenchmarkFixture, camera_scene: bpy.types.Scene, ui_pump: UiPump, studio_grade: Callable[[], tuple[bpy.types.SceneCompositorEffect, ...]]) -> Generator[float]:
    """Measures explicit EEVEE redraw and observes playback through the same composited viewport."""
    build_turntable_scene(camera_scene, object_count=OBJECTS, frame_count=WARMUP + MEASURED)
    camera_scene.render.engine = "BLENDER_EEVEE"

    def previewed(entry: bpy.types.SceneCompositorEffect) -> None:
        entry.enable_for_preview = True

    seq.iter(previewed)(studio_grade())
    area, region = ui_pump.area()
    space = area.spaces.active
    assert isinstance(space, bpy.types.SpaceView3D)
    assert space.region_3d is not None
    space.overlay.show_overlays = False
    shader_start = perf_counter_ns()
    space.shading.type, space.shading.use_compositor, space.region_3d.view_perspective = "RENDERED", "ALWAYS", "CAMERA"
    yield from ui_pump.step(2)
    yield from ui_pump.wait_shader_compilation()
    shader_settle = perf_counter_ns() - shader_start

    def drawn(frame: int, /) -> None:
        camera_scene.frame_set(frame)
        with bpy.context.temp_override(window=ui_pump.window, area=area, region=region):
            assert bpy.ops.wm.redraw_timer(type="DRAW_WIN_SWAP", iterations=1) == {"FINISHED"}

    def captured(frame: int, /) -> NDArray[numpy.uint8]:
        held: list[NDArray[numpy.uint8]] = []

        def read() -> None:
            match not held and bpy.context.region == region:
                case True:
                    x, y, width, height = gpu.state.viewport_get()
                    plane = gpu.state.active_framebuffer_get().read_color(x, y, width, height, 4, 0, "UBYTE")
                    held.append(numpy.asarray(plane, dtype=numpy.uint8, copy=False))
                case False:
                    pass

        with draw_handler(bpy.types.SpaceView3D, read, "WINDOW", "POST_PIXEL") as handler:
            settled(handler)
            drawn(frame)
        return held[0]

    def warmed(frame: int) -> Generator[float]:
        drawn(frame)
        yield from ui_pump.step()
        yield from ui_pump.wait_shader_compilation()

    yield from chain.from_iterable(map(warmed, range(1, WARMUP + 1)))
    frames = iter(range(WARMUP + 1, WARMUP + MEASURED + 1))
    benchmark.pedantic(lambda: drawn(next(frames)), rounds=MEASURED)
    assert not bpy.app.is_job_running("SHADER_COMPILATION")
    camera_scene.frame_set(camera_scene.frame_start)
    camera_scene.sync_mode, camera_scene.render.fps, camera_scene.render.fps_base = "NONE", 1000, 1.0
    playback: list[tuple[int, int]] = []

    def recorded(scene: bpy.types.Scene) -> None:
        match scene:
            case current if current == camera_scene:
                playback.append((current.frame_current, perf_counter_ns()))
            case _:
                pass

    def stopped() -> None:
        with bpy.context.temp_override(window=ui_pump.window, area=area, region=region):
            bpy.ops.screen.animation_cancel(restore_frame=False)

    with ExitStack() as cleanup:
        bpy.app.handlers.frame_change_post.append(recorded)
        cleanup.callback(bpy.app.handlers.frame_change_post.remove, recorded)
        with bpy.context.temp_override(window=ui_pump.window, area=area, region=region):
            assert bpy.ops.screen.animation_play() == {"FINISHED"}
        cleanup.callback(stopped)
        yield from ui_pump.until(lambda: len(playback) > TURNTABLE, timeout=30.0)

    started = playback[0][1]
    benchmark.extra_info |= {
        "viewport_initial_shader_settle_ns": shader_settle,
        "viewport_playback_frame_ns": (playback[-1][1] - started) / (len(playback) - 1),
        "viewport_playback": tuple((frame, instant - started) for frame, instant in playback),
    }
    proof_frame = camera_scene.frame_start + (camera_scene.frame_end - camera_scene.frame_start) // 2
    composited = captured(proof_frame)
    space.shading.use_compositor = "DISABLED"
    raw = captured(proof_frame)
    assert float(numpy.std(composited[..., :3])) > 0.0
    assert not numpy.array_equal(composited, raw)
    benchmark.extra_info["digest"] = digest_array(composited)
