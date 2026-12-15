"""Cycles hardware device selection independent of the graphics backend hosting Blender."""

from collections.abc import Iterable, Sequence
from enum import StrEnum
from typing import Literal, Protocol, runtime_checkable

import bpy
from expression.collections import seq

from rasm.blender.data import RnaPath, Snapshot, Value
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
    @property
    def meets_driver_requirement(self) -> bool: ...

    use: bool


@runtime_checkable
class _CyclesPreferences(Protocol):
    """Members of the runtime-registered Cycles preferences not declared by the static bpy stubs."""

    compute_device_type: str
    metalrt: str

    @property
    def devices(self) -> Iterable[_DeviceSetting]: ...
    def get_device_types(self, context: bpy.types.Context, /) -> Iterable[tuple[str, str, str, int]]: ...
    def get_device_list(self, compute_device_type: str, /) -> Sequence[_DeviceInfo]: ...
    def get_devices_for_type(self, compute_device_type: str, device_list: Sequence[_DeviceInfo], /) -> Iterable[_DeviceSetting]: ...


@runtime_checkable
class _CyclesScene(Protocol):
    device: Literal["CPU", "GPU"]


# --- [OPERATIONS] -----------------------------------------------------------------------


def _cycles_preferences() -> _CyclesPreferences | None:
    preferences = bpy.context.preferences
    addon = None if preferences is None else preferences.addons.get("cycles")
    cprefs = None if addon is None else addon.preferences
    return cprefs if isinstance(cprefs, _CyclesPreferences) else None


def _hardware_support(devices: Iterable[_DeviceInfo], device_type: str, /) -> tuple[bool, ...]:
    return tuple(device.use_hardware_raytracing for device in devices if device.type == device_type and device.meets_driver_requirement)


def available_backends() -> tuple[ComputeBackend, ...]:
    """Probes actual compatible Cycles devices, including MetalRT only when every selected Metal GPU supports it."""
    match _cycles_preferences():
        case None:
            return (ComputeBackend.CPU,)
        case cprefs:
            pass
    gpu_types = frozenset(backend.device_type for backend in ComputeBackend if backend is not ComputeBackend.CPU)
    supported = {
        device_type: support for device_type, *_ in cprefs.get_device_types(bpy.context) if device_type in gpu_types if (support := _hardware_support(cprefs.get_device_list(device_type), device_type))
    }
    return (ComputeBackend.CPU, *(backend for backend in ComputeBackend if backend.device_type in supported and (backend is not ComputeBackend.METAL_RT or all(supported[backend.device_type]))))


def resolve_backend(gpu_flag: GpuBackend | None, available: tuple[ComputeBackend, ...], /) -> ComputeBackend:
    """Selects an available Cycles compute device for the requested Blender graphics-host profile."""
    match gpu_flag:
        case GpuBackend.METAL if ComputeBackend.METAL_RT in available:
            return ComputeBackend.METAL_RT
        case GpuBackend.METAL if ComputeBackend.METAL in available:
            return ComputeBackend.METAL
        case GpuBackend.VULKAN:
            return next((backend for backend in (ComputeBackend.OPTIX, ComputeBackend.CUDA, ComputeBackend.HIP, ComputeBackend.ONEAPI) if backend in available), ComputeBackend.CPU)
        case _:
            return ComputeBackend.CPU


def configure_cycles_device(scene: bpy.types.Scene, backend: ComputeBackend, /, *, threads: int = 4) -> bool:
    """Configures the Cycles device and compositor, excluding CPU devices from dedicated GPU regimes."""

    def enable_gpu_devices(cprefs: _CyclesPreferences, /) -> bool:
        device_type = backend.device_type
        device_list = cprefs.get_device_list(device_type)
        hardware = _hardware_support(device_list, device_type)
        match hardware, backend:
            case (), _:
                return False
            case _, ComputeBackend.METAL_RT if not all(hardware):
                return False
            case _:
                selected = frozenset(device.id for device in cprefs.get_devices_for_type(device_type, device_list) if device.type == device_type and device.meets_driver_requirement)
                cprefs.compute_device_type = device_type
                match backend:
                    case ComputeBackend.METAL | ComputeBackend.METAL_RT:
                        cprefs.metalrt = "ON" if backend is ComputeBackend.METAL_RT else "OFF"
                    case _:
                        pass

                def select(device: _DeviceSetting, /) -> None:
                    device.use = device.type == device_type and device.id in selected

                seq.iter(select)(cprefs.devices)
                return bool(selected)

    settled(Snapshot.of(bpy.types.Scene, {("render", "engine"): "CYCLES"}).apply(scene).outcome)
    scene.render.threads_mode = "FIXED"
    scene.render.threads = threads
    match getattr(scene, "cycles", None):
        case _CyclesScene() as cycles:
            has_gpu = backend is not ComputeBackend.CPU
            match _cycles_preferences() if has_gpu else None:
                case prefs if not has_gpu or (prefs is not None and enable_gpu_devices(prefs)):
                    cycles.device = scene.render.compositor_device = "GPU" if has_gpu else "CPU"
                    return True
                case _:
                    return False
        case _:
            raise TypeError("Cycles has not registered its scene settings")


def configure_cycles_cpu(scene: bpy.types.Scene, /, *, samples: int = 1, threads: int | None = None, resolution: tuple[int, int] = (64, 64), film_transparent: bool = True) -> None:
    """Configures a deterministic CPU Cycles render for scene and pixel proofs."""
    members: dict[RnaPath, Value] = {("render", "engine"): "CYCLES", ("cycles", "device"): "CPU", ("cycles", "samples"): samples, ("cycles", "use_denoising"): False}
    settled(Snapshot.of(bpy.types.Scene, members).apply(scene).outcome)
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
