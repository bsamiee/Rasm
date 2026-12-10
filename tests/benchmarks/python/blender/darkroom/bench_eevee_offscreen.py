"""EEVEE Next offscreen turntable renders following the deferred shader barrier."""

from collections.abc import Set as AbstractSet
from pathlib import Path

import bpy
import pytest

from rasm.blender_host.bench.scenes import build_turntable_scene, wait_shaders_headless
from rasm.blender_host.pixels import assert_non_black, read_exr
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("release_benchmark_data")

_WARMUP_FRAMES = 10
_FRAME_COUNT = 12

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("object_count,height,width", [pytest.param(20, 360, 640, id="easy-20-objs-640x360"), pytest.param(200, 1080, 1920, id="hard-200-objs-1920x1080")])
def test_bench_eevee_offscreen_turntable(benchmark: BenchmarkFixture, camera_scene: bpy.types.Scene, blender_artifacts: Path, object_count: int, height: int, width: int) -> None:
    """Measures the offscreen renders of an animated turntable without EXR encoding in timing."""
    build_turntable_scene(camera_scene, object_count=object_count, frame_count=_FRAME_COUNT)
    camera_scene.render.engine = "BLENDER_EEVEE"
    camera_scene.render.resolution_x, camera_scene.render.resolution_y, camera_scene.render.resolution_percentage = width, height, 100
    camera_scene.render.image_settings.file_format = "OPEN_EXR"
    camera_scene.render.image_settings.color_depth, camera_scene.render.image_settings.color_mode = "32", "RGBA"

    for frame in range(1, _WARMUP_FRAMES + 1):
        camera_scene.frame_set(frame)
        assert bpy.ops.render.render(write_still=False) == {"FINISHED"}
        wait_shaders_headless()

    def run() -> AbstractSet[str]:
        camera_scene.frame_set(camera_scene.frame_current % _FRAME_COUNT + 1)
        return bpy.ops.render.render(write_still=False)

    assert benchmark(run) == {"FINISHED"}
    output_path = blender_artifacts / f"eevee_{object_count}_{width}x{height}.exr"
    camera_scene.render.filepath = str(output_path)
    assert bpy.ops.render.render(write_still=True) == {"FINISHED"}
    pixels = read_exr(output_path)
    assert pixels.shape == (height, width, 4)
    assert_non_black(pixels, label=f"eevee-{object_count}-{width}x{height}")
    benchmark.extra_info.update(digest=digest_array(pixels), mean_rgb=float(pixels[..., :3].mean()))
