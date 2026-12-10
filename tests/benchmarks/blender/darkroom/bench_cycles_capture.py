"""Benchmarks for Cycles architectural studio capture across CPU, METAL, and METAL-RT with EXR luminance oracles."""

from pathlib import Path
from typing import Literal

import bpy
from expression.extra.result import catch
import pytest
from rasm_bench_blender_support import (
    assert_non_black,
    available_backends,
    BenchmarkFixture,
    build_architectural_studio,
    ComputeBackend,
    configure_cycles_device,
    digest_array,
    parse_cycles_log,
    write_extra_metrics,
)
from rasm_blender_testing.pixels import read_exr

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("complexity,height,width,samples", [pytest.param("easy", 360, 640, 8, id="easy-640x360-8spp"), pytest.param("hard", 720, 1280, 32, id="hard-1280x720-32spp")])
def test_bench_cycles_studio_capture(
    benchmark: BenchmarkFixture, request: pytest.FixtureRequest, scene: bpy.types.Scene, blender_artifacts: Path, complexity: Literal["easy", "hard"], height: int, width: int, samples: int
) -> None:
    """Renders the procedural architectural studio under Cycles CPU or Metal/Metal-RT and validates EXR output and Cycles log metrics."""
    studio = build_architectural_studio(scene, complexity=complexity)
    gpu_flag = request.config.getoption("--blender-gpu-backend", default=None)
    backends = available_backends()
    backend = (
        ComputeBackend.METAL_RT
        if gpu_flag == "metal" and ComputeBackend.METAL_RT in backends
        else (ComputeBackend.VULKAN if gpu_flag == "vulkan" and ComputeBackend.VULKAN in backends else ComputeBackend.CPU)
    )
    assert configure_cycles_device(scene, backend, threads=4)

    scene.cycles.samples = samples
    scene.cycles.use_adaptive_sampling = False
    scene.cycles.use_denoising = False
    scene.render.resolution_x = width
    scene.render.resolution_y = height
    scene.render.resolution_percentage = 100
    scene.render.image_settings.file_format = "OPEN_EXR"
    scene.render.image_settings.color_depth = "32"
    scene.render.image_settings.color_mode = "RGBA"
    output_path = blender_artifacts / f"studio_{complexity}_{backend.value.lower()}.exr"
    scene.render.filepath = str(output_path)

    def run() -> Path:
        assert bpy.ops.render.render(write_still=True) == {"FINISHED"}
        return output_path

    rendered_path = benchmark(run)
    pixels = read_exr(rendered_path)
    assert pixels.shape == (height, width, 4)
    assert_non_black(pixels, label=f"cycles-{complexity}-{backend.value}")
    assert len(digest_array(pixels)) == 16

    log_file = blender_artifacts.parent / "blender.log"
    for log_text in catch(log_file.read_text, exception=OSError)(encoding="utf-8", errors="replace").to_option().to_list():
        parsed = parse_cycles_log(log_text)
        write_extra_metrics(
            blender_artifacts.parent, f"cycles_{complexity}_{backend.value.lower()}", {"triangles": studio.triangle_count, "backend": backend.value, "samples": samples, "passes": len(parsed)}
        )
