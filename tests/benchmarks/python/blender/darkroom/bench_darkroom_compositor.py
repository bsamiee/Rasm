"""Darkroom compositor stacks of the grade, optics, and film catalog regimes sampled over HD and UHD linear plates through the catalog's preview scene, on the CPU and the hardware compositor."""

from types import SimpleNamespace
from typing import Literal

import bpy
import gpu
import numpy
import pytest

from rasm.blender_host.pixels import assert_non_black, assert_pixels_close
from rasm.blender_host.sampling import PreviewSampler
from rasm.testing.arrays import digest_array, synthetic_hdr_grid
from rasm.testing.bench import BenchmarkFixture

# --- [CONSTANTS] ------------------------------------------------------------------------

REGIMES = tuple(pytest.param(regime, id=f"effects={regime}") for regime in ("grade", "optics", "film"))
SIZES = (pytest.param(1080, 1920, id="size=1920x1080"), pytest.param(2160, 3840, id="size=3840x2160"))
DEVICES = (pytest.param("CPU", id="device=cpu"), pytest.param("GPU", id="device=gpu", marks=pytest.mark.blender_gpu))

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("device", DEVICES)
@pytest.mark.parametrize("height,width", SIZES)
@pytest.mark.parametrize("regime", REGIMES)
def test_compositor_stacks(
    benchmark: BenchmarkFixture,
    request: pytest.FixtureRequest,
    darkroom: SimpleNamespace,
    camera_scene: bpy.types.Scene,
    sampler: PreviewSampler,
    regime: Literal["grade", "optics", "film"],
    height: int,
    width: int,
    device: Literal["CPU", "GPU"],
) -> None:
    """Measures one placed regime sampled over a linear plate on one device, checked against its untimed first sample and the untouched plate."""
    match device:
        case "GPU":
            gpu.init()
            assert gpu.platform.backend_type_get() == request.config.getoption("--blender-gpu-backend").upper()
        case "CPU":
            pass
    sampler.device(device)
    load = darkroom.module
    stops: float | None
    match regime:
        case "grade":
            stops = 0.5
            effects = (load("effects.grade.primary").primary, load("effects.grade.colorimetry").white_balance, load("effects.grade.curves").curves)
        case "optics":
            stops = None
            glare = load("effects.optics.glare")
            lens = load("effects.optics.lens")
            effects = (glare.bloom, glare.glare, lens.distortion, lens.aberration, lens.vignette)
        case "film":
            stops = 0.35
            effects = (
                load("effects.optics.glare").halation,
                load("effects.grade.grain").grain,
                load("effects.formation.tone").neutral,
                load("effects.formation.display").formation,
                load("effects.finish.dither").dither,
            )
    exposure = load("effects.grade.exposure")
    first = () if stops is None else (darkroom.place(camera_scene, exposure.exposure, values={exposure.STOPS.key: stops}),)
    entries = (*first, *(darkroom.place(camera_scene, effect) for effect in effects))
    plate = synthetic_hdr_grid(height, width, channels=4, seed=42)
    reference = sampler(entries, plate)
    rendered = benchmark(sampler, entries, plate)
    assert sampler.runtime.render.compositor_device == device
    assert rendered.shape == plate.shape
    assert_non_black(rendered, label=f"compositor-{width}x{height}-{device}")
    assert not numpy.allclose(rendered[..., :3], plate[..., :3], atol=1e-4)
    assert_pixels_close(rendered, reference, atol=1e-5, label=f"compositor-{width}x{height}-{device}-repeat")
    benchmark.extra_info["digest"] = digest_array(rendered)
