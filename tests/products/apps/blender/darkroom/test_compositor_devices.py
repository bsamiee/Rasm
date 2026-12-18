"""Cycles device selection and CPU and GPU parity for Darkroom compositor stacks."""

from collections.abc import Callable, Mapping
import sys
from types import SimpleNamespace

import bpy
import gpu
import numpy
import pytest

from rasm.blender_host.bench.devices import available_backends, ComputeBackend, configure_cycles_device, resolve_backend
from rasm.blender_host.pixels import assert_pixels_close
from rasm.blender_host.plugin import preview_sampler, PreviewSampler
from rasm.blender_host.runner import GpuBackend
from rasm.testing.arrays import synthetic_hdr_grid

# --- [CONSTANTS] ------------------------------------------------------------------------

_STACKS = (
    pytest.param(lambda catalog: ((catalog.exposure, {catalog.STOPS.key: 0.75}), (catalog.primary, None), (catalog.white_balance, None), (catalog.curves, None)), id="stack=pointwise-grade"),
    pytest.param(lambda catalog: ((catalog.exposure, {catalog.STOPS.key: -0.5}), (catalog.neutral, None), (catalog.formation, None)), id="stack=tone-formation"),
)

# --- [OPERATIONS] -----------------------------------------------------------------------


@pytest.mark.parametrize(
    ("graphics", "available", "expected"),
    (
        pytest.param(None, (ComputeBackend.CPU, ComputeBackend.OPTIX), ComputeBackend.CPU, id="cpu-profile"),
        pytest.param(GpuBackend.METAL, (ComputeBackend.CPU, ComputeBackend.OPTIX), None, id="metal-unavailable"),
        pytest.param(GpuBackend.METAL, (ComputeBackend.CPU, ComputeBackend.METAL), ComputeBackend.METAL, id="metal-without-ray-tracing"),
        pytest.param(GpuBackend.METAL, (ComputeBackend.METAL, ComputeBackend.METAL_RT), ComputeBackend.METAL_RT, id="prefer-metalrt"),
        pytest.param(GpuBackend.VULKAN, (ComputeBackend.CPU,), None, id="vulkan-without-compute-gpu"),
        pytest.param(GpuBackend.VULKAN, (ComputeBackend.CUDA, ComputeBackend.OPTIX), ComputeBackend.OPTIX, id="prefer-optix"),
        pytest.param(GpuBackend.OPENGL, (ComputeBackend.CPU, ComputeBackend.HIP), ComputeBackend.HIP, id="opengl-with-hip"),
        pytest.param(GpuBackend.OPENGL, (ComputeBackend.CPU,), None, id="opengl-without-compute-gpu"),
    ),
)
def test_cycles_profile_resolves_eligible_compute_backend(graphics: GpuBackend | None, available: tuple[ComputeBackend, ...], expected: ComputeBackend | None) -> None:
    assert resolve_backend(graphics, available) is expected


@pytest.mark.parametrize(
    ("driver_compatible", "metal_rt", "expected"),
    (
        pytest.param(False, (True,), (ComputeBackend.CPU,), id="unsupported-driver"),
        pytest.param(True, (False, True), (ComputeBackend.CPU, ComputeBackend.METAL), id="mixed-metalrt-support"),
    ),
)
def test_unavailable_metalrt_preserves_scene_and_preferences(
    scene: bpy.types.Scene, monkeypatch: pytest.MonkeyPatch, driver_compatible: bool, metal_rt: tuple[bool, ...], expected: tuple[ComputeBackend, ...]
) -> None:
    preferences = bpy.context.preferences
    assert preferences is not None
    cycles_preferences = preferences.addons["cycles"].preferences
    assert cycles_preferences is not None
    cpu = SimpleNamespace(type="CPU", meets_driver_requirement=True, use_hardware_raytracing=False)
    metal = tuple(SimpleNamespace(type="METAL", meets_driver_requirement=driver_compatible, use_hardware_raytracing=support) for support in metal_rt)

    def reject_device_update(*_args: object) -> None:
        pytest.fail("An availability query updated the Cycles device preferences")

    monkeypatch.setattr(type(cycles_preferences), "get_device_types", lambda *_args: (("METAL", "Metal", "", 5),))
    monkeypatch.setattr(type(cycles_preferences), "update_device_entries", reject_device_update)
    monkeypatch.setattr(sys.modules["_cycles"], "available_devices", lambda _type: (cpu, *metal))
    scene.render.engine = "BLENDER_EEVEE"
    scene.render.threads_mode = "AUTO"
    settings = (scene.render.threads, scene.render.compositor_device, scene.path_resolve("cycles.device"))
    devices = (cycles_preferences.path_resolve("compute_device_type"), cycles_preferences.path_resolve("metalrt"))

    assert available_backends() == expected
    assert not configure_cycles_device(scene, ComputeBackend.METAL_RT, threads=2)
    assert (scene.render.engine, scene.render.threads_mode) == ("BLENDER_EEVEE", "AUTO")
    assert (scene.render.threads, scene.render.compositor_device, scene.path_resolve("cycles.device")) == settings
    assert (cycles_preferences.path_resolve("compute_device_type"), cycles_preferences.path_resolve("metalrt")) == devices


@pytest.mark.parametrize("stack", _STACKS)
def test_gpu_compositor_matches_cpu_compositor(
    darkroom: SimpleNamespace, camera_scene: bpy.types.Scene, sampler: PreviewSampler, stack: Callable[[SimpleNamespace], tuple[tuple[object, Mapping[object, object] | None], ...]]
) -> None:
    """A placed stack sampled on the GPU compositor matches the same stack on the CPU compositor within float tolerance, both moving the plate."""
    entries = tuple(darkroom.place(camera_scene, effect, values=values) for effect, values in stack(darkroom.catalog))
    plate = synthetic_hdr_grid(48, 80, channels=4, seed=1187)
    sampler.device("CPU")
    cpu_device = sampler.runtime.render.compositor_device
    runtime_uid = sampler.runtime.session_uid
    with preview_sampler(sampler.identity, camera_scene, render_module=sampler.render_module, preview=sampler.preview) as borrowed:
        assert borrowed.runtime.session_uid == runtime_uid
        reference = borrowed(entries, plate)
        created = {block.session_uid for owner in (borrowed.preview.image, borrowed.preview.capture) for block, _ in owner.held(borrowed.identity)}
        assert len(created) == 2
    assert sampler.runtime.session_uid == runtime_uid
    assert created.isdisjoint(block.session_uid for block in bpy.data.all_ids)
    gpu.init()
    assert (backend := gpu.platform.backend_type_get()) not in {"NONE", "UNKNOWN"}, backend
    sampler.device("GPU")
    hardware = sampler(entries, plate)
    assert (cpu_device, sampler.runtime.render.compositor_device) == ("CPU", "GPU")
    assert not numpy.allclose(reference[..., :3], plate[..., :3], atol=1e-3)
    assert_pixels_close(hardware, reference, rtol=1e-3, atol=1e-4, label="gpu-against-cpu")
