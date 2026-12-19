"""Cycles device selection and CPU and GPU parity for Darkroom compositor stacks."""

from os import environ
from pathlib import Path
import sys
from types import SimpleNamespace

import bpy
import gpu
import numpy
import pytest

from rasm.blender_host.bench.devices import available_backends, ComputeBackend, configure_cycles_device, resolve_backend
from rasm.blender_host.pixels import assert_pixels_close
from rasm.blender_host.plugin import Installed
from rasm.blender_host.runner import GpuBackend
from rasm.blender_host.sampling import EffectPlacement, preview_sampler, PreviewSampler
from rasm.testing.arrays import synthetic_hdr_grid

# --- [CONSTANTS] ------------------------------------------------------------------------

STACKS = (pytest.param(0.75, False, id="stack=pointwise-grade"), pytest.param(-0.5, True, id="stack=tone-formation"))

# --- [OPERATIONS] -----------------------------------------------------------------------


@pytest.mark.parametrize(
    "graphics, available, expected",
    [
        pytest.param(None, (ComputeBackend.CPU, ComputeBackend.OPTIX), ComputeBackend.CPU, id="cpu-profile"),
        pytest.param(GpuBackend.METAL, (ComputeBackend.CPU, ComputeBackend.OPTIX), None, id="metal-unavailable"),
        pytest.param(GpuBackend.METAL, (ComputeBackend.CPU, ComputeBackend.METAL), ComputeBackend.METAL, id="metal-without-ray-tracing"),
        pytest.param(GpuBackend.METAL, (ComputeBackend.METAL, ComputeBackend.METAL_RT), ComputeBackend.METAL_RT, id="prefer-metalrt"),
        pytest.param(GpuBackend.VULKAN, (ComputeBackend.CPU,), None, id="vulkan-without-compute-gpu"),
        pytest.param(GpuBackend.VULKAN, (ComputeBackend.CUDA, ComputeBackend.OPTIX), ComputeBackend.OPTIX, id="prefer-optix"),
        pytest.param(GpuBackend.OPENGL, (ComputeBackend.CPU, ComputeBackend.HIP), ComputeBackend.HIP, id="opengl-with-hip"),
        pytest.param(GpuBackend.OPENGL, (ComputeBackend.CPU,), None, id="opengl-without-compute-gpu"),
    ],
)
def test_cycles_profile_resolves_eligible_compute_backend(graphics: GpuBackend | None, available: tuple[ComputeBackend, ...], expected: ComputeBackend | None) -> None:
    """Explicit GPU profiles require compatible compute hardware and prefer native ray tracing."""
    assert resolve_backend(graphics, available) is expected


@pytest.mark.parametrize(
    "driver_compatible, expected",
    [pytest.param(False, (ComputeBackend.CPU,), id="unsupported-driver"), pytest.param(True, (ComputeBackend.CPU, ComputeBackend.METAL, ComputeBackend.METAL_RT), id="mixed-metalrt-support")],
)
def test_metalrt_selects_compatible_devices_and_restores_settings(scene: bpy.types.Scene, monkeypatch: pytest.MonkeyPatch, expected: tuple[ComputeBackend, ...], *, driver_compatible: bool) -> None:
    """Use driver-compatible ray-tracing devices inside the scope and restore actual Blender state on exit."""
    preferences = bpy.context.preferences
    assert preferences is not None
    cycles_preferences = preferences.addons["cycles"].preferences
    assert cycles_preferences is not None
    native = sys.modules["_cycles"]
    cuda, optix, hip, _, oneapi, hiprt = native.get_device_types()
    cpu = SimpleNamespace(id="test-cpu", name="CPU", type="CPU", meets_driver_requirement=True, use_hardware_raytracing=False)
    metal = (
        SimpleNamespace(id="test-rt", name="RT", type="METAL", meets_driver_requirement=driver_compatible, use_hardware_raytracing=True),
        SimpleNamespace(id="test-metal", name="Metal", type="METAL", meets_driver_requirement=driver_compatible, use_hardware_raytracing=False),
        SimpleNamespace(id="test-old", name="Old driver", type="METAL", meets_driver_requirement=False, use_hardware_raytracing=True),
    )
    monkeypatch.setenv("CYCLES_METALRT", "0")
    monkeypatch.setattr(native, "get_device_types", lambda: (cuda, optix, hip, True, oneapi, hiprt))
    monkeypatch.setattr(native, "available_devices", lambda kind: (*metal, cpu) if kind == "METAL" else (cpu,))
    scene.render.engine = "BLENDER_EEVEE"
    scene.render.threads_mode = "FIXED"
    scene.render.threads = 3
    scene.render.threads_mode = "AUTO"
    scene.render.compositor_device = "CPU"

    def device_preferences() -> tuple[object, ...]:
        devices = cycles_preferences.path_resolve("devices")
        assert isinstance(devices, bpy.types.bpy_prop_collection)
        return (
            cycles_preferences.path_resolve("compute_device_type"),
            cycles_preferences.path_resolve("metalrt"),
            tuple(tuple(entry.path_resolve(name) for name in ("type", "id", "name", "use")) for entry in devices if isinstance(entry, bpy.types.PropertyGroup)),
        )

    before = device_preferences()
    scene_device = scene.path_resolve("cycles.device")
    assert available_backends() == expected
    assert device_preferences() == before
    with configure_cycles_device(scene, ComputeBackend.METAL_RT, threads=2) as configured:
        assert configured == driver_compatible
        match configured:
            case True:
                assert (scene.render.engine, scene.render.threads_mode, scene.render.threads, scene.render.compositor_device) == ("CYCLES", "FIXED", 2, "GPU")
                assert scene.path_resolve("cycles.device") == "GPU"
                assert (cycles_preferences.path_resolve("compute_device_type"), cycles_preferences.path_resolve("metalrt")) == ("METAL", "ON")
                assert environ["CYCLES_METALRT"] == "1"
                devices = cycles_preferences.path_resolve("devices")
                assert isinstance(devices, bpy.types.bpy_prop_collection)
                assert {entry.id for entry in devices if entry.type in {"METAL", "CPU"} and entry.use} == {"test-rt"}
            case False:
                assert device_preferences() == before
                assert scene.render.engine == "BLENDER_EEVEE"
    assert device_preferences() == before
    assert environ["CYCLES_METALRT"] == "0"
    assert (scene.render.engine, scene.render.threads_mode, scene.render.compositor_device, scene.path_resolve("cycles.device")) == ("BLENDER_EEVEE", "AUTO", "CPU", scene_device)
    scene.render.threads_mode = "FIXED"
    assert scene.render.threads == 3


@pytest.mark.blender_replay
@pytest.mark.parametrize("stops,formation", STACKS)
def test_gpu_compositor_matches_cpu_compositor(
    installed: Installed, place_effect: EffectPlacement, camera_scene: bpy.types.Scene, sampler: PreviewSampler, blender_artifacts: Path, stops: float, *, formation: bool
) -> None:
    """A placed stack sampled on the GPU compositor matches the same stack on the CPU compositor within float tolerance, both moving the plate."""
    exposure = installed("effects.grade.exposure")
    first = place_effect(camera_scene, exposure.exposure, values={exposure.STOPS.key: stops})
    effects = (
        (installed("effects.formation.tone").neutral, installed("effects.formation.display").formation)
        if formation
        else (installed("effects.grade.primary").primary, installed("effects.grade.colorimetry").white_balance, installed("effects.grade.curves").curves)
    )
    entries = (first, *(place_effect(camera_scene, effect) for effect in effects))
    plate = synthetic_hdr_grid(48, 80, channels=4, seed=1187)
    sampler.device("CPU")
    runtime_uid = sampler.runtime.session_uid
    baseline = {image.session_uid for image in bpy.data.images}
    with preview_sampler(sampler.identity, camera_scene, preview=sampler.preview) as borrowed:
        assert borrowed.runtime.session_uid == runtime_uid
        assert borrowed.runtime.render.compositor_device == "CPU"
        reference = borrowed(entries, plate)
        created = {image.session_uid for image in bpy.data.images if image.is_runtime_data} - baseline
        assert created, "A compositor sample owns a native runtime image"
    assert sampler.runtime.session_uid == runtime_uid
    assert created.isdisjoint(image.session_uid for image in bpy.data.images)
    gpu.init()
    assert (backend := gpu.platform.backend_type_get()) not in {"NONE", "UNKNOWN"}, backend
    sampler.device("GPU")
    hardware = sampler(entries, plate)
    assert sampler.runtime.render.compositor_device == "GPU"
    assert not numpy.allclose(reference[..., :3], plate[..., :3], atol=1e-3)
    assert_pixels_close(hardware, reference, rtol=1e-3, atol=1e-4, artifacts=blender_artifacts, label="gpu-against-cpu")
