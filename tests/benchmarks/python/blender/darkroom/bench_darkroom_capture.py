"""Darkroom studio capture on a Cycles GPU, separating a scene's first render from steady capture."""

from collections.abc import Callable
from pathlib import Path
from time import perf_counter_ns
from typing import Literal

import bpy
import gpu
import numpy
import pytest

from rasm.blender.data.rna.snapshots import assigned
from rasm.blender_host.bench.devices import available_backends, configure_cycles_device, resolve_backend
from rasm.blender_host.bench.scenes import build_architectural_studio
from rasm.blender_host.pixels import assert_non_black, read_exr
from rasm.testing.arrays import digest_array
from rasm.testing.bench import BenchmarkFixture
from rasm.testing.outcomes import settled

# --- [CONSTANTS] ------------------------------------------------------------------------

_STUDIO = (
    pytest.param("easy", (1280, 720), 32, id="studio=compact-size=1280x720-samples=32"),
    pytest.param("hard", (1280, 720), 32, id="studio=volumetric-size=1280x720-samples=32"),
    pytest.param("hard", (1920, 1080), 32, id="studio=volumetric-size=1920x1080-samples=32"),
    pytest.param("hard", (1280, 720), 64, id="studio=volumetric-size=1280x720-samples=64"),
)

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.blender_gpu
@pytest.mark.parametrize("complexity,resolution,samples", _STUDIO)
def test_cycles_capture(
    benchmark: BenchmarkFixture,
    request: pytest.FixtureRequest,
    camera_scene: bpy.types.Scene,
    blender_artifacts: Path,
    studio_grade: Callable[[], tuple[bpy.types.SceneCompositorEffect, ...]],
    render_studio: Callable[[], frozenset[str]],
    complexity: Literal["easy", "hard"],
    resolution: tuple[int, int],
    samples: int,
) -> None:
    """Measures repeated capture of the same graded frame with independent scene, pixel-count, and sample-count comparisons."""
    graphics = request.config.getoption("--blender-gpu-backend")
    assert graphics is not None, "Cycles capture requires an explicit Blender graphics profile"
    available = available_backends()
    backend = resolve_backend(graphics, available)
    assert backend is not None, f"No compatible Cycles GPU for the {graphics!r} graphics profile. Available compute backends: {', '.join(available) or 'none'}"
    gpu.init()
    assert gpu.platform.backend_type_get() == graphics.name
    width, height = resolution
    output = blender_artifacts / f"studio_{complexity}_{width}x{height}_{samples}.exr"
    with configure_cycles_device(camera_scene, backend) as configured:
        assert configured, f"Cycles could not configure {backend} for the {graphics} graphics profile"
        build_architectural_studio(camera_scene, complexity=complexity)
        settled(assigned(camera_scene, {("cycles", "samples"): samples, ("cycles", "use_adaptive_sampling"): False, ("cycles", "use_denoising"): False}))
        camera_scene.render.resolution_x, camera_scene.render.resolution_y = resolution
        camera_scene.render.resolution_percentage = 100
        camera_scene.render.image_settings.file_format = "OPEN_EXR"
        studio_grade()
        started = perf_counter_ns()
        first_result = render_studio()
        first_frame = perf_counter_ns() - started
        assert first_result == {"FINISHED"}
        assert benchmark.pedantic(render_studio, rounds=3) == {"FINISHED"}
        next(image for image in bpy.data.images if image.type == "RENDER_RESULT").save_render(str(output), scene=camera_scene)
    pixels = read_exr(output)
    assert pixels.shape[:2] == (height, width)
    assert_non_black(pixels, label=f"cycles-{complexity}")
    low, high = numpy.quantile(pixels[..., :3], (0.1, 0.9), axis=(0, 1))
    assert numpy.any(high - low > 1e-3), f"Cycles {complexity} studio render has no spatial contrast"
    benchmark.extra_info |= {
        "digest": digest_array(pixels),
        "scene_first_frame_ns": first_frame,
        "compute_backend": backend.value,
        "resolution": resolution,
        "samples": samples,
        "denoising": False,
        "frame": camera_scene.frame_current,
    }
