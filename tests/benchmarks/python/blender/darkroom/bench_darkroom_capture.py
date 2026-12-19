"""Darkroom studio capture on a Cycles GPU, with one measured render per session."""

from functools import partial
from pathlib import Path
from types import SimpleNamespace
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

_COMPLEXITIES = (pytest.param("easy", id="complexity=easy"), pytest.param("hard", id="complexity=hard"))

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.blender_gpu
@pytest.mark.parametrize("complexity", _COMPLEXITIES)
def test_cycles_capture(
    benchmark: BenchmarkFixture, request: pytest.FixtureRequest, darkroom: SimpleNamespace, camera_scene: bpy.types.Scene, blender_artifacts: Path, complexity: Literal["easy", "hard"]
) -> None:
    """Measures one Darkroom render of the graded studio at 1280x720 and 32 samples, a warmup render loading kernels and building the scene outside the round, the result saved and read back after it."""
    graphics = request.config.getoption("--blender-gpu-backend")
    assert graphics is not None, "Cycles capture requires an explicit Blender graphics profile"
    available = available_backends()
    backend = resolve_backend(graphics, available)
    assert backend is not None, f"No compatible Cycles GPU for the {graphics!r} graphics profile. Available compute backends: {', '.join(available) or 'none'}"
    gpu.init()
    assert gpu.platform.backend_type_get() == graphics.name
    output = blender_artifacts / f"studio_{complexity}.exr"
    with configure_cycles_device(camera_scene, backend) as configured:
        assert configured, f"Cycles could not configure {backend} for the {graphics} graphics profile"
        benchmark.extra_info["compute_backend"] = backend.value
        build_architectural_studio(camera_scene, complexity=complexity)
        settled(assigned(camera_scene, {("cycles", "samples"): 32, ("cycles", "use_adaptive_sampling"): False, ("cycles", "use_denoising"): False}))
        camera_scene.render.resolution_x, camera_scene.render.resolution_y = 1280, 720
        camera_scene.render.image_settings.file_format = "OPEN_EXR"
        darkroom.graded(camera_scene)
        rendered = partial(darkroom.chain.render.rendered, darkroom.identity, camera_scene, darkroom.execution.RenderCall(review=False))
        assert settled(benchmark.pedantic(rendered, rounds=1, warmup_rounds=1)) == {"FINISHED"}
        next(image for image in bpy.data.images if image.type == "RENDER_RESULT").save_render(str(output), scene=camera_scene)
    pixels = read_exr(output)
    assert pixels.shape[:2] == (720, 1280)
    assert_non_black(pixels, label=f"cycles-{complexity}")
    low, high = numpy.quantile(pixels[..., :3], (0.1, 0.9), axis=(0, 1))
    assert numpy.any(high - low > 1e-3), f"Cycles {complexity} studio render has no spatial contrast"
    benchmark.extra_info["digest"] = digest_array(pixels)
