"""Benchmarks for EEVEE Next offscreen renders and viewport playback behind Blender's `SHADER_COMPILATION` barrier."""

from pathlib import Path

import bpy
import pytest
from rasm_bench_blender_support import assert_non_black, BenchmarkFixture, build_turntable_scene, digest_array, wait_for_shaders, write_extra_metrics
from rasm_blender_testing.pixels import read_exr

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("object_count,height,width", [pytest.param(20, 360, 640, id="easy-20-objs-640x360"), pytest.param(200, 1080, 1920, id="hard-200-objs-1920x1080")])
def test_bench_eevee_offscreen_turntable(benchmark: BenchmarkFixture, scene: bpy.types.Scene, blender_artifacts: Path, object_count: int, height: int, width: int) -> None:
    """Measures EEVEE Next offscreen turntable rendering across Easy (20 objs, 360p) and Hard (200 objs, 1080p) regimes."""
    build_turntable_scene(scene, object_count=object_count, frame_count=12)
    scene.render.engine = "BLENDER_EEVEE"
    scene.render.resolution_x = width
    scene.render.resolution_y = height
    scene.render.resolution_percentage = 100
    scene.render.image_settings.file_format = "OPEN_EXR"
    scene.render.image_settings.color_depth = "32"
    scene.render.image_settings.color_mode = "RGBA"
    output_path = blender_artifacts / f"eevee_{object_count}_{width}x{height}.exr"
    scene.render.filepath = str(output_path)

    scene.frame_set(1)
    assert bpy.ops.render.render(write_still=True) == {"FINISHED"}
    assert wait_for_shaders()

    frame_cursor = 1

    def run() -> Path:
        nonlocal frame_cursor
        frame_cursor = (frame_cursor % 12) + 1
        scene.frame_set(frame_cursor)
        assert bpy.ops.render.render(write_still=True) == {"FINISHED"}
        return output_path

    rendered_path = benchmark(run)
    pixels = read_exr(rendered_path)
    assert pixels.shape == (height, width, 4)
    assert_non_black(pixels, label=f"eevee-{object_count}-{width}x{height}")
    assert len(digest_array(pixels)) == 16
    write_extra_metrics(blender_artifacts.parent, f"eevee_{object_count}_{width}x{height}", {"object_count": object_count, "resolution": [width, height], "mean_rgb": float(pixels[..., :3].mean())})
