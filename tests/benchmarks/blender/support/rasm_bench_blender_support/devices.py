"""Cycles and Compositor compute backend selection (`CPU`, `METAL`, `METAL_RT`, `VULKAN`) inside Blender 5.4."""

from enum import StrEnum

import bpy

# --- [TYPES] ----------------------------------------------------------------------------


class ComputeBackend(StrEnum):
    """Explicit compute device profile for Cycles and Compositor benchmark regimes."""

    CPU = "CPU"
    METAL = "METAL"
    METAL_RT = "METAL_RT"
    VULKAN = "VULKAN"


# --- [OPERATIONS] -----------------------------------------------------------------------


def _cycles_preferences() -> bpy.types.AddonPreferences | None:
    preferences = bpy.context.preferences
    if preferences is None:
        return None
    addon = preferences.addons.get("cycles")
    return None if addon is None else addon.preferences


def available_backends() -> tuple[ComputeBackend, ...]:
    """Probes live Blender Cycles preferences and returns supported compute backends on this host."""
    cprefs = _cycles_preferences()
    if cprefs is None:
        return (ComputeBackend.CPU,)
    found: list[ComputeBackend] = [ComputeBackend.CPU]
    device_prop = cprefs.bl_rna.properties.get("compute_device_type")
    supported = frozenset(item.identifier for item in device_prop.enum_items) if isinstance(device_prop, bpy.types.EnumProperty) else frozenset()
    if "METAL" in supported:
        found.extend((ComputeBackend.METAL, ComputeBackend.METAL_RT))
    if "VULKAN" in supported:
        found.append(ComputeBackend.VULKAN)
    return tuple(found)


def configure_cycles_device(scene: bpy.types.Scene, backend: ComputeBackend, /, *, threads: int = 4) -> bool:
    """Configures `scene.cycles.device`, `scene.render.compositor_device`, and Cycles MetalRT preferences; returns `True` when active."""
    scene.render.engine = "CYCLES"
    scene.render.threads_mode = "FIXED"
    scene.render.threads = threads
    if backend is ComputeBackend.CPU:
        scene.cycles.device = "CPU"
        scene.render.compositor_device = "CPU"
        return True

    cprefs = _cycles_preferences()
    if cprefs is None:
        return False
    device_type = "METAL" if backend in {ComputeBackend.METAL, ComputeBackend.METAL_RT} else "VULKAN"
    cprefs.compute_device_type = device_type
    if device_type == "METAL" and hasattr(cprefs, "metalrt"):
        cprefs.metalrt = "ON" if backend is ComputeBackend.METAL_RT else "OFF"
    cprefs.get_devices()
    matched = False
    for device in cprefs.devices:
        enabled = device.type == device_type
        device.use = enabled
        matched = matched or enabled
    if not matched:
        return False
    scene.cycles.device = "GPU"
    scene.render.compositor_device = "GPU"
    return True


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ComputeBackend", "available_backends", "configure_cycles_device"]
