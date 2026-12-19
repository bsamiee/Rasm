"""Cycles hardware device selection independent of the graphics backend hosting Blender."""

from collections.abc import Generator, Iterable, Sequence
from contextlib import contextmanager, ExitStack
from enum import StrEnum
from os import environ
import sys
from typing import get_protocol_members, Protocol, runtime_checkable, TypeIs

import bpy
from expression.collections import seq

from rasm.blender.data.rna.descriptors import Value
from rasm.blender.data.rna.paths import RnaPath
from rasm.blender.data.rna.snapshots import assigned
from rasm.blender_host.runner import GpuBackend
from rasm.testing.outcomes import settled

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

    name: str
    use: bool


class _CyclesPreferences(Protocol):
    """Members of the runtime-registered Cycles preferences not declared by the static bpy stubs."""

    compute_device_type: str
    metalrt: str

    @property
    def devices(self) -> "bpy.types.bpy_prop_collection_idprop[_DeviceSetting]": ...
    def get_device_types(self, context: bpy.types.Context, /) -> Iterable[tuple[str, str, str, int]]: ...
    def get_num_gpu_devices(self) -> int: ...
    def update_device_entries(self, device_list: Sequence[_DeviceInfo], /) -> None: ...


@runtime_checkable
class _CyclesDevices(Protocol):
    def available_devices(self, compute_device_type: str, /) -> Sequence[_DeviceInfo]: ...


# --- [CONSTANTS] ------------------------------------------------------------------------

_METAL_BACKENDS = (ComputeBackend.METAL_RT, ComputeBackend.METAL)
_GPU_BACKENDS = (ComputeBackend.OPTIX, ComputeBackend.CUDA, ComputeBackend.HIP, ComputeBackend.ONEAPI, *_METAL_BACKENDS)
_METALRT_OVERRIDE = "CYCLES_METALRT"


# --- [OPERATIONS] -----------------------------------------------------------------------


def _is_cycles_preferences(value: object, /) -> TypeIs[_CyclesPreferences]:
    return isinstance(value, bpy.types.AddonPreferences) and all(hasattr(value, member) for member in get_protocol_members(_CyclesPreferences))


def _cycles_devices() -> tuple[_CyclesPreferences, _CyclesDevices] | None:
    preferences = bpy.context.preferences
    addon = None if preferences is None else preferences.addons.get("cycles")
    preferences_value: object = None if addon is None else addon.preferences
    native: object = sys.modules.get("_cycles")
    match preferences_value, native:
        case candidate, _CyclesDevices() as module if _is_cycles_preferences(candidate):
            return candidate, module
        case _:
            return None


def _eligible_devices(backend: ComputeBackend, devices: Iterable[_DeviceInfo], /) -> tuple[_DeviceInfo, ...]:
    return tuple(device for device in devices if device.type == backend.device_type and device.meets_driver_requirement and (backend is not ComputeBackend.METAL_RT or device.use_hardware_raytracing))


def available_backends() -> tuple[ComputeBackend, ...]:
    """Return compatible Cycles backends without writing device preferences."""
    match _cycles_devices():
        case None:
            return ()
        case cprefs, native:
            gpu_types = frozenset(backend.device_type for backend in _GPU_BACKENDS)
            supported = (ComputeBackend.CPU.value, *(kind for kind, *_ in cprefs.get_device_types(bpy.context) if kind in gpu_types))
            devices = {kind: native.available_devices(kind) for kind in supported}
            return tuple(backend for backend in ComputeBackend if _eligible_devices(backend, devices.get(backend.device_type, ())))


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


def _configure_gpu(restore: ExitStack, backend: ComputeBackend, /) -> bool:
    kind = backend.device_type
    match _cycles_devices():
        case cprefs, native if any(supported == kind for supported, *_ in cprefs.get_device_types(bpy.context)):
            discovered = native.available_devices(kind)
            match frozenset(device.id for device in _eligible_devices(backend, discovered)):
                case selected if selected:
                    _apply_gpu(restore, cprefs, backend, discovered, selected)
                    return True
                case _:
                    return False
        case _:
            return False


def _apply_gpu(restore: ExitStack, cprefs: _CyclesPreferences, backend: ComputeBackend, discovered: Sequence[_DeviceInfo], selected: frozenset[str], /) -> None:
    kind = backend.device_type
    related = (kind, ComputeBackend.CPU.value)
    devices = cprefs.devices
    entry_count = len(devices)
    before = {(device.type, device.id): (device.name, device.use) for device in devices if device.type in related}

    def restore_entry(device: _DeviceSetting, /) -> None:
        match before.get((device.type, device.id)):
            case name, use if (device.name, device.use) != (name, use):
                device.name, device.use = name, use
            case _:
                pass

    def restore_devices() -> None:
        seq.iter(devices.remove)(range(len(devices) - 1, entry_count - 1, -1))
        seq.iter(restore_entry)(device for device in devices if device.type in related)

    def select(device: _DeviceSetting, /) -> None:
        device.use = device.type == kind and device.id in selected

    restore.callback(setattr, cprefs, "compute_device_type", cprefs.compute_device_type)
    restore.callback(restore_devices)
    cprefs.update_device_entries(tuple(device for device in discovered if device.type in related))
    seq.iter(select)(device for device in cprefs.devices if device.type in related)
    match backend:
        case ComputeBackend.METAL | ComputeBackend.METAL_RT:
            ray_tracing = backend is ComputeBackend.METAL_RT
            match environ.get(_METALRT_OVERRIDE):
                case str(override):
                    restore.callback(environ.__setitem__, _METALRT_OVERRIDE, override)
                    environ[_METALRT_OVERRIDE] = "1" if ray_tracing else "0"
                case None:
                    pass
            restore.callback(setattr, cprefs, "metalrt", cprefs.metalrt)
            cprefs.metalrt = "ON" if ray_tracing else "OFF"
        case _:
            pass
    cprefs.compute_device_type = kind
    match cprefs.get_num_gpu_devices():
        case active if active != len(selected):
            raise RuntimeError(f"Cycles selected {active} of {len(selected)} expected {backend} devices")
        case _:
            pass


@contextmanager
def configure_cycles_device(scene: bpy.types.Scene, backend: ComputeBackend, /, *, threads: int = 4) -> Generator[bool]:
    """Use a Cycles device for a render scope. Yield false when the device is unavailable."""
    with ExitStack() as restore:
        match "cycles" in scene.bl_rna.properties and (backend is ComputeBackend.CPU or _configure_gpu(restore, backend)):
            case False:
                yield False
            case True:
                render = scene.render
                device = "CPU" if backend is ComputeBackend.CPU else "GPU"
                previous: dict[RnaPath, Value] = {
                    ("render", "engine"): render.engine,
                    ("render", "compositor_device"): render.compositor_device,
                    ("cycles", "device"): str(scene.path_resolve("cycles.device")),
                }
                restore.callback(lambda: settled(assigned(scene, previous)))
                restore.callback(setattr, render, "threads_mode", render.threads_mode)
                render.threads_mode = "FIXED"
                restore.callback(setattr, render, "threads", render.threads)
                render.threads = threads
                settled(assigned(scene, {("render", "engine"): "CYCLES", ("render", "compositor_device"): device, ("cycles", "device"): device}))
                yield True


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
