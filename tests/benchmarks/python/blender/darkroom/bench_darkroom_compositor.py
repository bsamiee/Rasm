"""Darkroom compositor stacks of the grade, optics, and film catalog regimes sampled over HD and UHD linear plates through the catalog's preview scene, on the CPU and the hardware compositor."""

from collections.abc import Callable
from typing import Literal

import bpy
import gpu
import numpy
import pytest

from rasm.blender.render.compositor.catalog import OfferedEffects
from rasm.blender_host.pixels import assert_non_black, assert_pixels_close
from rasm.blender_host.sampling import EffectPlacement, PreviewSampler
from rasm.testing.arrays import digest_array, synthetic_hdr_grid
from rasm.testing.bench import BenchmarkFixture

# --- [CONSTANTS] ------------------------------------------------------------------------

REGIMES = (
    pytest.param(("primary", "white_balance", "curves"), 0.5, id="effects=grade"),
    pytest.param(("bloom", "glare", "distortion", "aberration", "vignette"), None, id="effects=optics"),
    pytest.param(("halation", "grain", "neutral", "formation", "dither"), 0.35, id="effects=film"),
)
SIZES = (pytest.param(1080, 1920, id="size=1920x1080"), pytest.param(2160, 3840, id="size=3840x2160"))
DEVICES = (pytest.param("CPU", id="device=cpu"), pytest.param("GPU", id="device=gpu", marks=pytest.mark.blender_gpu))

# --- [BENCHMARKS] -----------------------------------------------------------------------


@pytest.mark.parametrize("device", DEVICES)
@pytest.mark.parametrize("height,width", SIZES)
@pytest.mark.parametrize("effects,stops", REGIMES)
def test_compositor_stacks(
    benchmark: BenchmarkFixture,
    request: pytest.FixtureRequest,
    offered: OfferedEffects,
    place: EffectPlacement,
    exposed: Callable[[bpy.types.Scene, float], bpy.types.SceneCompositorEffect],
    sampler: PreviewSampler,
    effects: tuple[str, ...],
    stops: float | None,
    height: int,
    width: int,
    device: Literal["CPU", "GPU"],
) -> None:
    """Measures one placed regime sampled over a linear plate on one device, checked against its untimed first sample and the untouched plate."""
    if device == "GPU":
        gpu.init()
        assert gpu.platform.backend_type_get() == request.config.getoption("--blender-gpu-backend").name
    sampler.device(device)
    first = () if stops is None else (exposed(sampler.scene, stops),)
    entries = (*first, *(place(sampler.scene, offered.keyed[key]) for key in effects))
    plate = synthetic_hdr_grid(height, width, channels=4, seed=42)
    reference = sampler(entries, plate)
    rendered = benchmark(sampler, entries, plate)
    assert sampler.runtime.render.compositor_device == device
    assert rendered.shape == plate.shape
    assert_non_black(rendered, label=f"compositor-{width}x{height}-{device}")
    assert not numpy.allclose(rendered[..., :3], plate[..., :3], atol=1e-4)
    assert_pixels_close(rendered, reference, atol=1e-5, label=f"compositor-{width}x{height}-{device}-repeat")
    benchmark.extra_info["digest"] = digest_array(rendered)
