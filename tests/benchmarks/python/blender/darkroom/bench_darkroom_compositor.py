"""Darkroom compositor stacks of the grade, optics, and film catalog regimes sampled over HD and UHD linear plates through the catalog's preview scene, on the CPU and the hardware compositor."""

from collections.abc import Callable, Mapping
from types import SimpleNamespace
from typing import Literal

import bpy
import gpu
import numpy
import pytest

from rasm.blender.data.lifecycle.identity import Key
from rasm.blender.data.rna.descriptors import Value
from rasm.blender.render.compositor.effects import CompositorEffect
from rasm.blender_host.pixels import assert_non_black, assert_pixels_close
from rasm.blender_host.plugin import PreviewSampler
from rasm.testing.arrays import digest_array, synthetic_hdr_grid
from rasm.testing.bench import BenchmarkFixture

# --- [CONSTANTS] ------------------------------------------------------------------------

REGIMES = (
    pytest.param(lambda catalog, stops: ((catalog.exposure, {stops: 0.5}), (catalog.primary, None), (catalog.white_balance, None), (catalog.curves, None)), id="effects=grade"),
    pytest.param(lambda catalog, _stops: ((catalog.bloom, None), (catalog.glare, None), (catalog.distortion, None), (catalog.aberration, None), (catalog.vignette, None)), id="effects=optics"),
    pytest.param(
        lambda catalog, stops: ((catalog.exposure, {stops: 0.35}), (catalog.halation, None), (catalog.grain, None), (catalog.neutral, None), (catalog.formation, None), (catalog.dither, None)),
        id="effects=film",
    ),
)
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
    regime: Callable[[SimpleNamespace, Key], tuple[tuple[CompositorEffect, Mapping[Key, Value] | None], ...]],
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
    stops = darkroom.module("effects.grade.exposure").STOPS.key
    entries = tuple(darkroom.place(camera_scene, effect, values=values) for effect, values in regime(darkroom.catalog, stops))
    plate = synthetic_hdr_grid(height, width, channels=4, seed=42)
    reference = sampler(entries, plate)
    rendered = benchmark(sampler, entries, plate)
    assert sampler.runtime.render.compositor_device == device
    assert rendered.shape == plate.shape
    assert_non_black(rendered, label=f"compositor-{width}x{height}-{device}")
    assert not numpy.allclose(rendered[..., :3], plate[..., :3], atol=1e-4)
    assert_pixels_close(rendered, reference, atol=1e-5, label=f"compositor-{width}x{height}-{device}-repeat")
    benchmark.extra_info["digest"] = digest_array(rendered)
