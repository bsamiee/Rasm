"""Cycles hardware device selection independent of the graphics backend hosting Blender."""

from collections.abc import Iterable, Sequence
from enum import StrEnum
from typing import get_protocol_members, Literal, Protocol, TypeIs

import bpy

from rasm.testing import settled
from rasm_extension.data import RnaPath, Snapshot, Value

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


class _CyclesPreferences(Protocol):
    """Members of the runtime-registered Cycles preferences not declared by the static bpy stubs."""

    compute_device_type: str
    metalrt: str

    @property
    def devices(self) -> Iterable[_DeviceSetting]: ...
    def get_device_types(self, context: bpy.types.Context, /) -> Iterable[tuple[str, str, str, int]]: ...
    def get_device_list(self, compute_device_type: str, /) -> Sequence[_DeviceInfo]: ...
    def get_devices_for_type(self, compute_device_type: str, device_list: Sequence[_DeviceInfo], /) -> Iterable[_DeviceSetting]: ...


class _CyclesScene(Protocol):
    device: Literal["CPU", "GPU"]


# --- [OPERATIONS] -----------------------------------------------------------------------


def _has_protocol[P](value: object, shape: type[P], /) -> TypeIs[P]:
    return all(hasattr(value, member) for member in get_protocol_members(shape))


def _cycles_preferences() -> _CyclesPreferences | None:
    preferences = bpy.context.preferences
    addon = None if preferences is None else preferences.addons.get("cycles")
    cprefs = None if addon is None else addon.preferences
    return cprefs if _has_protocol(cprefs, _CyclesPreferences) else None


def _hardware_support(devices: Iterable[_DeviceInfo], device_type: str, /) -> tuple[bool, ...]:
    return tuple(device.use_hardware_raytracing for device in devices if device.type == device_type and device.meets_driver_requirement)


def available_backends() -> tuple[ComputeBackend, ...]:
    """Probes actual compatible Cycles devices, including MetalRT only when every selected Metal GPU supports it."""
    cprefs = _cycles_preferences()
    if cprefs is None:
        return (ComputeBackend.CPU,)
    gpu_types = frozenset(backend.device_type for backend in ComputeBackend if backend is not ComputeBackend.CPU)
    supported = {
        device_type: support for device_type, *_ in cprefs.get_device_types(bpy.context) if device_type in gpu_types if (support := _hardware_support(cprefs.get_device_list(device_type), device_type))
    }
    return (ComputeBackend.CPU, *(backend for backend in ComputeBackend if backend.device_type in supported and (backend is not ComputeBackend.METAL_RT or all(supported[backend.device_type]))))


def resolve_backend(gpu_flag: str | None, available: tuple[ComputeBackend, ...], /) -> ComputeBackend:
    """Selects an available Cycles compute device for the requested Blender graphics-host profile."""
    match gpu_flag:
        case "metal" if ComputeBackend.METAL_RT in available:
            return ComputeBackend.METAL_RT
        case "metal" if ComputeBackend.METAL in available:
            return ComputeBackend.METAL
        case "vulkan":
            return next((backend for backend in (ComputeBackend.OPTIX, ComputeBackend.CUDA, ComputeBackend.HIP, ComputeBackend.ONEAPI) if backend in available), ComputeBackend.CPU)
        case _:
            return ComputeBackend.CPU


def _enable_gpu_devices(cprefs: _CyclesPreferences, backend: ComputeBackend, /) -> bool:
    device_type = backend.device_type
    device_list = cprefs.get_device_list(device_type)
    hardware = _hardware_support(device_list, device_type)
    if not hardware or (backend is ComputeBackend.METAL_RT and not all(hardware)):
        return False
    selected = frozenset(device.id for device in cprefs.get_devices_for_type(device_type, device_list) if device.type == device_type and device.meets_driver_requirement)
    cprefs.compute_device_type = device_type
    if backend in {ComputeBackend.METAL, ComputeBackend.METAL_RT}:
        cprefs.metalrt = "ON" if backend is ComputeBackend.METAL_RT else "OFF"
    for device in cprefs.devices:
        device.use = device.type == device_type and device.id in selected
    return bool(selected)


def configure_cycles_device(scene: bpy.types.Scene, backend: ComputeBackend, /, *, threads: int = 4) -> bool:
    """Configures the Cycles device and compositor, excluding CPU devices from dedicated GPU regimes."""
    settled(Snapshot.of(bpy.types.Scene, {("render", "engine"): "CYCLES"}).apply(scene).outcome)
    scene.render.threads_mode = "FIXED"
    scene.render.threads = threads
    cycles = getattr(scene, "cycles", None)
    if not _has_protocol(cycles, _CyclesScene):
        raise RuntimeError("Cycles has not registered its scene settings")
    match backend:
        case ComputeBackend.CPU:
            cycles.device = "CPU"
            scene.render.compositor_device = "CPU"
            return True
        case _:
            cprefs = _cycles_preferences()
            if cprefs is None or not _enable_gpu_devices(cprefs, backend):
                return False
            cycles.device = "GPU"
            scene.render.compositor_device = "GPU"
            return True


def configure_cycles_cpu(scene: bpy.types.Scene, /, *, samples: int = 1, threads: int | None = None, resolution: tuple[int, int] = (64, 64), film_transparent: bool = True) -> None:
    """Configures a deterministic CPU Cycles render for scene and pixel proofs."""
    members: dict[RnaPath, Value] = {("render", "engine"): "CYCLES", ("cycles", "device"): "CPU", ("cycles", "samples"): samples, ("cycles", "use_denoising"): False}
    settled(Snapshot.of(bpy.types.Scene, members).apply(scene).outcome)
    scene.render.resolution_x, scene.render.resolution_y = resolution
    scene.render.resolution_percentage = 100
    scene.render.film_transparent = film_transparent
    if threads is not None:
        scene.render.threads_mode, scene.render.threads = "FIXED", threads


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ComputeBackend", "available_backends", "configure_cycles_cpu", "configure_cycles_device", "resolve_backend"]
