"""Benchmarks for Darkroom compositor effect stacks across Grade, Optics, and Full Film regimes at HD and 4K."""

from pathlib import Path
from time import perf_counter
from typing import Literal

import bpy
import gpu
import numpy as np
import pytest
from tests.benchmarks.python.blender.darkroom.conftest import DarkroomHost

from rasm.blender_host.pixels import assert_non_black, assert_pixels_close
from rasm.blender_host.plugin import PreviewSampler
from rasm.testing.arrays import digest_array, synthetic_hdr_grid
from rasm.testing.bench import BenchmarkFixture

# --- [CONSTANTS] ------------------------------------------------------------------------

pytestmark = pytest.mark.usefixtures("release_benchmark_data")

# --- [OPERATIONS] -----------------------------------------------------------------------


def _place_stack(darkroom: DarkroomHost, scene: bpy.types.Scene, profile: Literal["grade", "optics", "film"]) -> tuple[bpy.types.SceneCompositorEffect, ...]:
    catalog = darkroom.catalog
    match profile:
        case "grade":
            stops, effects = 0.5, (catalog.primary, catalog.white_balance, catalog.curves)
        case "optics":
            stops, effects = None, (catalog.bloom, catalog.glare, catalog.distortion, catalog.aberration, catalog.vignette)
        case "film":
            stops, effects = 0.35, (catalog.halation, catalog.grain, catalog.neutral, catalog.formation, catalog.dither)

    exposure = () if stops is None else (darkroom.place(scene, catalog.exposure, values={catalog.STOPS.key: stops}),)
    return (*exposure, *(darkroom.place(scene, effect) for effect in effects))


# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("profile", ["grade", "optics", "film"])
@pytest.mark.parametrize("height,width", [(1080, 1920), (2160, 3840)], ids=("1080p", "4k"))
def test_bench_darkroom_compositor_stacks(
    benchmark: BenchmarkFixture, darkroom: DarkroomHost, camera_scene: bpy.types.Scene, sampler: PreviewSampler, profile: Literal["grade", "optics", "film"], height: int, width: int
) -> None:
    """Measures CPU compositor stacks across 1080p and 4K linear plates."""
    sampler.device("CPU")
    entries = _place_stack(darkroom, camera_scene, profile)
    plane = synthetic_hdr_grid(height, width, channels=4, seed=42)
    reference = sampler(entries, plane)

    rendered = benchmark(sampler, entries, plane)
    assert rendered.shape == plane.shape
    assert_non_black(rendered, label=f"compositor-{profile}-{width}x{height}")
    assert not np.allclose(rendered[..., :3], plane[..., :3], atol=1e-4)
    assert_pixels_close(rendered, reference, atol=1e-5, label=f"compositor-{profile}-repeat")
    benchmark.extra_info["digest"] = digest_array(rendered)


@pytest.mark.blender_gpu
@pytest.mark.parametrize("profile", ["grade", "optics", "film"])
@pytest.mark.parametrize("height,width", [(1080, 1920), (2160, 3840)], ids=("1080p", "4k"))
def test_bench_darkroom_compositor_cpu_vs_gpu_parity(
    benchmark: BenchmarkFixture,
    request: pytest.FixtureRequest,
    darkroom: DarkroomHost,
    camera_scene: bpy.types.Scene,
    sampler: PreviewSampler,
    blender_artifacts: Path,
    profile: Literal["grade", "optics", "film"],
    height: int,
    width: int,
) -> None:
    """Measures hardware compositor execution and checks the output against the CPU at the same frame."""
    gpu_backend = request.config.getoption("--blender-gpu-backend", default=None)
    assert gpu_backend in {"metal", "vulkan", "opengl"}, "CPU/GPU compositor parity requires an explicit hardware graphics backend"
    entries = _place_stack(darkroom, camera_scene, profile)
    plane = synthetic_hdr_grid(height, width, channels=4, seed=42)
    sampler.device("CPU")
    sampler(entries, plane)
    started = perf_counter()
    cpu_ref = sampler(entries, plane)
    cpu_s = perf_counter() - started
    cpu_alpha = sampler(entries, plane, alpha=True)[..., 3]

    gpu.init()
    assert gpu.platform.backend_type_get() == gpu_backend.upper()
    sampler.device("GPU")
    sampler(entries, plane)
    measured = benchmark(sampler, entries, plane)
    assert sampler.runtime.render.compositor_device == "GPU"
    assert_non_black(measured, label=f"compositor-parity-{profile}")
    actual = np.dstack((measured[..., :3], sampler(entries, plane, alpha=True)[..., 3]))
    assert_pixels_close(actual, np.dstack((cpu_ref[..., :3], cpu_alpha)), atol=1e-3 if profile == "grade" else 2e-3, artifacts=blender_artifacts, label=f"compositor-cpu-vs-gpu-{profile}")
    benchmark.extra_info.update(digest=digest_array(actual), cpu_reference_s=cpu_s, gpu_backend=gpu_backend)
