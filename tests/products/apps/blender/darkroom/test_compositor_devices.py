"""CPU and GPU compositor parity of Darkroom catalog stacks: the GPU compositor matches the CPU compositor on one plate."""

from collections.abc import Callable, Mapping
from types import SimpleNamespace

import bpy
import gpu
import numpy
import pytest

from rasm.blender_host.pixels import assert_pixels_close
from rasm.blender_host.plugin import preview_sampler, PreviewSampler
from rasm.testing.arrays import synthetic_hdr_grid

# --- [CONSTANTS] ------------------------------------------------------------------------

_STACKS = (
    pytest.param(lambda catalog: ((catalog.exposure, {catalog.STOPS.key: 0.75}), (catalog.primary, None), (catalog.white_balance, None), (catalog.curves, None)), id="stack=pointwise-grade"),
    pytest.param(lambda catalog: ((catalog.exposure, {catalog.STOPS.key: -0.5}), (catalog.neutral, None), (catalog.formation, None)), id="stack=tone-formation"),
)

# --- [OPERATIONS] -----------------------------------------------------------------------


@pytest.mark.parametrize("stack", _STACKS)
def test_gpu_compositor_matches_cpu_compositor(
    darkroom: SimpleNamespace, camera_scene: bpy.types.Scene, sampler: PreviewSampler, stack: Callable[[SimpleNamespace], tuple[tuple[object, Mapping[object, object] | None], ...]]
) -> None:
    """A placed stack sampled on the GPU compositor matches the same stack on the CPU compositor within float tolerance, both moving the plate."""
    entries = tuple(darkroom.place(camera_scene, effect, values=values) for effect, values in stack(darkroom.catalog))
    plate = synthetic_hdr_grid(48, 80, channels=4, seed=1187)
    sampler.device("CPU")
    reference = sampler(entries, plate)
    cpu_device = sampler.runtime.render.compositor_device
    runtime_uid = sampler.runtime.session_uid
    with preview_sampler(sampler.identity, camera_scene, render_module=sampler.render_module, preview=sampler.preview) as borrowed:
        assert borrowed.runtime.session_uid == runtime_uid
    assert sampler.runtime.session_uid == runtime_uid
    gpu.init()
    assert (backend := gpu.platform.backend_type_get()) not in {"NONE", "UNKNOWN"}, backend
    sampler.device("GPU")
    hardware = sampler(entries, plate)
    assert (cpu_device, sampler.runtime.render.compositor_device) == ("CPU", "GPU")
    assert not numpy.allclose(reference[..., :3], plate[..., :3], atol=1e-3)
    assert_pixels_close(hardware, reference, rtol=1e-3, atol=1e-4, label="gpu-against-cpu")
