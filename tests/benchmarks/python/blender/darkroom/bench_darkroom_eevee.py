"""EEVEE turntables through Darkroom: the staged final render of a graded frame at HD and UHD in `bench`, and the rendered viewport redrawn through the Darkroom viewport compositor per frame in `-c viewport`."""

from collections import deque
from collections.abc import Generator
from functools import partial
from itertools import chain
from pathlib import Path
from types import SimpleNamespace

import bpy
import gpu
import numpy
from numpy.typing import NDArray
import pytest

from rasm.blender.ui import draw_handler
from rasm.blender_host.bench.scenes import build_turntable_scene, digest_scene_geometry
from rasm.blender_host.pixels import assert_non_black, read_exr
from rasm.blender_host.plugin import UiPump
from rasm.testing import settled
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("release_benchmark_data")

_OBJECTS = 200
_TURNTABLE = 12
_WARMUP = 10
_MEASURED = 120
_SIZES = (pytest.param(1920, 1080, id="size=1920x1080"), pytest.param(3840, 2160, id="size=3840x2160"))

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("width,height", _SIZES)
def test_eevee_offscreen(benchmark: BenchmarkFixture, darkroom: SimpleNamespace, camera_scene: bpy.types.Scene, blender_artifacts: Path, width: int, height: int) -> None:
    """Measures a Darkroom EEVEE turntable render after two warmup renders compile the scene's shaders, with EXR readback outside the rounds."""
    build_turntable_scene(camera_scene, object_count=_OBJECTS, frame_count=_TURNTABLE)
    camera_scene.render.engine = "BLENDER_EEVEE"
    camera_scene.render.resolution_x, camera_scene.render.resolution_y = width, height
    camera_scene.render.image_settings.file_format = "OPEN_EXR"
    darkroom.graded(camera_scene)

    def advanced() -> None:
        camera_scene.frame_set(camera_scene.frame_current % _TURNTABLE + 1)

    rendered = partial(darkroom.catalog.render.rendered, darkroom.identity, camera_scene, darkroom.render.RenderCall(review=False))
    assert settled(benchmark.pedantic(rendered, setup=advanced, rounds=30, warmup_rounds=2)) == {"FINISHED"}
    output = blender_artifacts / f"eevee_{width}x{height}.exr"
    next(image for image in bpy.data.images if image.type == "RENDER_RESULT").save_render(str(output), scene=camera_scene)
    pixels = read_exr(output)
    assert pixels.shape[:2] == (height, width)
    assert_non_black(pixels, label=f"eevee-{width}x{height}")
    benchmark.extra_info["digest"] = digest_array(pixels)


@pytest.mark.blender_ui
def test_eevee_viewport(benchmark: BenchmarkFixture, darkroom: SimpleNamespace, camera_scene: bpy.types.Scene, ui_pump: UiPump) -> Generator[float]:
    """Measures one rendered viewport redraw through the Darkroom viewport compositor per turntable frame, every shader compiled before the rounds, the composited frame differing from the frame without the compositor."""
    build_turntable_scene(camera_scene, object_count=_OBJECTS, frame_count=_WARMUP + _MEASURED)
    camera_scene.render.engine = "BLENDER_EEVEE"

    def previewed(entry: bpy.types.SceneCompositorEffect) -> None:
        entry.enable_for_preview = True

    deque(map(previewed, darkroom.graded(camera_scene)), maxlen=0)
    area, region = ui_pump.area()
    space = area.spaces.active
    assert isinstance(space, bpy.types.SpaceView3D)
    assert space.region_3d is not None
    space.overlay.show_overlays = False
    space.shading.type, space.shading.use_compositor, space.region_3d.view_perspective = "RENDERED", "ALWAYS", "CAMERA"
    yield from ui_pump.step(2)
    yield from ui_pump.wait_shader_compilation()

    def drawn(frame: int, /) -> None:
        camera_scene.frame_set(frame)
        with bpy.context.temp_override(window=ui_pump.window, area=area, region=region):
            assert bpy.ops.wm.redraw_timer(type="DRAW_WIN_SWAP", iterations=1) == {"FINISHED"}

    def captured() -> Generator[float, None, NDArray[numpy.uint8]]:
        held: list[NDArray[numpy.uint8]] = []

        def read() -> None:
            match not held and bpy.context.region == region:
                case True:
                    x, y, width, height = gpu.state.viewport_get()
                    held.append(numpy.asarray(gpu.state.active_framebuffer_get().read_color(x, y, width, height, 4, 0, "UBYTE").to_list(), dtype=numpy.uint8).reshape(height, width, 4))
                case False:
                    pass

        with draw_handler(bpy.types.SpaceView3D, read, "WINDOW", "POST_PIXEL") as handler:
            settled(handler)
            area.tag_redraw()
            yield from ui_pump.until(lambda: bool(held))
        return held[0]

    def warmed(frame: int) -> Generator[float]:
        drawn(frame)
        yield from ui_pump.step()
        yield from ui_pump.wait_shader_compilation()

    yield from chain.from_iterable(map(warmed, range(1, _WARMUP + 1)))
    frames = iter(range(_WARMUP + 1, _WARMUP + _MEASURED + 1))
    benchmark.pedantic(lambda: drawn(next(frames)), rounds=_MEASURED)
    assert not bpy.app.is_job_running("SHADER_COMPILATION")
    composited = yield from captured()
    space.shading.use_compositor = "DISABLED"
    raw = yield from captured()
    assert float(numpy.std(composited[..., :3])) > 0.0
    assert not numpy.array_equal(composited, raw)
    benchmark.extra_info["digest"] = digest_scene_geometry(camera_scene)
