"""Cycles hardware device selection independent of the graphics backend hosting Blender."""

from collections.abc import Iterable, Sequence
from enum import StrEnum
import sys
from typing import Protocol, runtime_checkable

import bpy
from expression.collections import seq

from rasm.blender.data import assigned
from rasm.blender_host.runner import GpuBackend
from rasm.testing import settled

# --- [TYPES] ----------------------------------------------------------------------------


class ComputeBackend(StrEnum):
    """Cycles compute devices and explicit Metal ray-tracing regimes."""

    CPU = "CPU"
    METAL = "METAL"
    METAL_RT = "METAL_RT"
    OPTIX = "OPTIX"
    CUDA = "CUDA"
    HIP = "HIP"
    ONEAPI = "ONEAPI"

    @property
    def device_type(self) -> str:
        """The corresponding Cycles preference device type."""
        return ComputeBackend.METAL.value if self is ComputeBackend.METAL_RT else self.value


class _DeviceInfo(Protocol):
    @property
    def id(self) -> str: ...
    @property
    def name(self) -> str: ...
    @property
    def type(self) -> str: ...
    @property
    def meets_driver_requirement(self) -> bool: ...
    @property
    def use_hardware_raytracing(self) -> bool: ...


class _DeviceSetting(Protocol):
    @property
    def id(self) -> str: ...
    @property
    def type(self) -> str: ...

    use: bool


@runtime_checkable
class _CyclesPreferences(Protocol):
    """Members of the runtime-registered Cycles preferences not declared by the static bpy stubs."""

    compute_device_type: str
    metalrt: str

    @property
    def devices(self) -> Iterable[_DeviceSetting]: ...
    def get_device_types(self, context: bpy.types.Context, /) -> Iterable[tuple[str, str, str, int]]: ...
    def update_device_entries(self, device_list: Sequence[_DeviceInfo], /) -> None: ...


@runtime_checkable
class _CyclesDevices(Protocol):
    def available_devices(self, compute_device_type: str, /) -> Sequence[_DeviceInfo]: ...


# --- [CONSTANTS] ------------------------------------------------------------------------

_METAL_BACKENDS = (ComputeBackend.METAL_RT, ComputeBackend.METAL)
_GPU_BACKENDS = (ComputeBackend.OPTIX, ComputeBackend.CUDA, ComputeBackend.HIP, ComputeBackend.ONEAPI, *_METAL_BACKENDS)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _cycles_devices() -> tuple[_CyclesPreferences, _CyclesDevices] | None:
    preferences = bpy.context.preferences
    addon = None if preferences is None else preferences.addons.get("cycles")
    cprefs = None if addon is None else addon.preferences
    native = sys.modules.get("_cycles")
    return (cprefs, native) if isinstance(cprefs, _CyclesPreferences) and isinstance(native, _CyclesDevices) else None


def _eligible_devices(backend: ComputeBackend, devices: Iterable[_DeviceInfo], /) -> tuple[_DeviceInfo, ...]:
    eligible = tuple(device for device in devices if device.type == backend.device_type and device.meets_driver_requirement)
    return () if backend is ComputeBackend.METAL_RT and not all(device.use_hardware_raytracing for device in eligible) else eligible


def available_backends() -> tuple[ComputeBackend, ...]:
    """Return compatible Cycles backends without writing device preferences."""
    match _cycles_devices():
        case None:
            return ()
        case cprefs, native:
            gpu_types = frozenset(backend.device_type for backend in _GPU_BACKENDS)
            devices = {kind: native.available_devices(kind) for kind, *_ in cprefs.get_device_types(bpy.context) if kind in gpu_types}
            return (ComputeBackend.CPU, *(backend for backend in ComputeBackend if _eligible_devices(backend, devices.get(backend.device_type, ()))))


def resolve_backend(gpu_flag: GpuBackend | None, available: Sequence[ComputeBackend], /) -> ComputeBackend | None:
    """Select an eligible Cycles backend for the Blender graphics profile."""
    match gpu_flag:
        case None:
            candidates = (ComputeBackend.CPU,)
        case GpuBackend.METAL:
            candidates = _METAL_BACKENDS
        case GpuBackend.VULKAN | GpuBackend.OPENGL:
            candidates = _GPU_BACKENDS
    return next((backend for backend in candidates if backend in available), None)


def _configure_gpu(backend: ComputeBackend, /) -> bool:
    match _cycles_devices():
        case None:
            return False
        case cprefs, native:
            device_type = backend.device_type
            if not any(kind == device_type for kind, *_ in cprefs.get_device_types(bpy.context)):
                return False
            devices = _eligible_devices(backend, native.available_devices(device_type))
            if not devices:
                return False

            selected = frozenset(device.id for device in devices)
            cprefs.update_device_entries(devices)

            def select(device: _DeviceSetting, /) -> None:
                device.use = device.type == device_type and device.id in selected

            seq.iter(select)(device for device in cprefs.devices if device.type in (device_type, ComputeBackend.CPU))
            if backend in _METAL_BACKENDS:
                cprefs.metalrt = "ON" if backend is ComputeBackend.METAL_RT else "OFF"
            cprefs.compute_device_type = device_type
            return True


def configure_cycles_device(scene: bpy.types.Scene, backend: ComputeBackend, /, *, threads: int = 4) -> bool:
    """Configure Cycles and the compositor, returning false for an unavailable backend."""
    if "cycles" not in scene.bl_rna.properties or (backend is not ComputeBackend.CPU and not _configure_gpu(backend)):
        return False
    device = "CPU" if backend is ComputeBackend.CPU else "GPU"
    settled(
        assigned(
            scene,
            {("render", "engine"): "CYCLES", ("render", "threads_mode"): "FIXED", ("render", "threads"): threads, ("render", "compositor_device"): device, ("cycles", "device"): device},
        )
    )
    return True


def configure_cycles_cpu(scene: bpy.types.Scene, /, *, samples: int = 1, threads: int | None = None, resolution: tuple[int, int] = (64, 64), film_transparent: bool = True) -> None:
    """Configures a deterministic CPU Cycles render for scene and pixel proofs."""
    settled(assigned(scene, {("render", "engine"): "CYCLES", ("cycles", "device"): "CPU", ("cycles", "samples"): samples, ("cycles", "use_denoising"): False}))
    scene.render.resolution_x, scene.render.resolution_y = resolution
    scene.render.resolution_percentage = 100
    scene.render.film_transparent = film_transparent
    match threads:
        case None:
            pass
        case count:
            scene.render.threads_mode, scene.render.threads = "FIXED", count


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ComputeBackend", "available_backends", "configure_cycles_cpu", "configure_cycles_device", "resolve_backend"]
