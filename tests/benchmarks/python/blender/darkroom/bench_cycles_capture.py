"""Cycles architectural studio capture across CPU and available hardware devices."""

from pathlib import Path

import bpy
import pytest

from rasm.blender_host.bench.devices import available_backends, ComputeBackend, configure_cycles_device
from rasm.blender_host.bench.scenes import build_architectural_studio
from rasm.blender_host.pixels import assert_non_black, read_exr
from rasm.testing import settled
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture
from rasm_extension.data import assigned

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("release_benchmark_data")

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("backend", available_backends(), ids=lambda backend: backend.value.lower())
@pytest.mark.parametrize("height,width,samples", [pytest.param(720, 1280, 32, id="1280x720-32spp"), pytest.param(1080, 1920, 64, id="1920x1080-64spp")])
def test_bench_cycles_studio_capture(benchmark: BenchmarkFixture, camera_scene: bpy.types.Scene, blender_artifacts: Path, backend: ComputeBackend, height: int, width: int, samples: int) -> None:
    """Measures render wall time without EXR writes and records independent linear pixel evidence."""
    assert configure_cycles_device(camera_scene, backend)
    studio = build_architectural_studio(camera_scene, complexity="hard")
    assert studio.triangle_count >= 100_000

    settled(assigned(camera_scene, {("cycles", "samples"): samples, ("cycles", "use_adaptive_sampling"): False, ("cycles", "use_denoising"): False}))
    camera_scene.render.resolution_x, camera_scene.render.resolution_y, camera_scene.render.resolution_percentage = width, height, 100
    camera_scene.render.image_settings.file_format = "OPEN_EXR"
    camera_scene.render.image_settings.color_depth, camera_scene.render.image_settings.color_mode = "32", "RGBA"

    assert benchmark(bpy.ops.render.render, write_still=False) == {"FINISHED"}
    output_path = blender_artifacts / f"studio_{backend.value.lower()}_{width}x{height}.exr"
    result = next(image for image in bpy.data.images if image.type == "RENDER_RESULT")
    result.save_render(str(output_path), scene=camera_scene)
    pixels = read_exr(output_path)
    assert pixels.shape == (height, width, 4)
    assert_non_black(pixels, label=f"cycles-{backend.value}")
    benchmark.extra_info.update(digest=digest_array(pixels), triangles=studio.triangle_count, backend=backend.value, samples=samples, mean_rgb=float(pixels[..., :3].mean()))
