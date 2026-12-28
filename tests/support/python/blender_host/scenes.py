"""Scene content whose rendered pixels a case can state beforehand."""

from pathlib import Path
from typing import Literal

import bpy
from cycles.properties import CyclesPreferences

# --- [OPERATIONS] -----------------------------------------------------------------------


def use_cycles(
    scene: bpy.types.Scene,
    /,
    *,
    device: Literal["CPU", "GPU"] = "CPU",
    backend: Literal["CUDA", "HIP", "METAL", "ONEAPI", "OPTIX"] | None = None,
    ray_tracing: bool | None = None,
    samples: int = 1,
    threads: int | None = None,
    resolution: tuple[int, int] = (64, 64),
    film_transparent: bool = True,
) -> None:
    """Render the scene through Cycles at a fixed sample count with no denoising, so equal scenes give equal pixels.

    A GPU is the first Cycles finds, or the first of `backend`, and traces rays in hardware where it thinks best, or always or never as `ray_tracing` states.
    """
    if device == "GPU":
        _choose_gpu(backend, ray_tracing=ray_tracing)
    render = scene.render
    assign(render, engine="CYCLES")
    assign(scene.path_resolve("cycles"), device=device, samples=samples, use_denoising=False)
    render.resolution_x, render.resolution_y = resolution
    render.resolution_percentage = 100
    render.film_transparent = film_transparent
    if threads is not None:
        render.threads_mode, render.threads = "FIXED", threads


def _choose_gpu(backend: str | None, /, *, ray_tracing: bool | None) -> None:
    """Choose a backend Cycles finds a device for whose driver is new enough, each of its GPUs starting enabled."""
    preferences = bpy.context.preferences
    assert preferences is not None
    cycles = preferences.addons["cycles"].preferences
    assert isinstance(cycles, CyclesPreferences)
    found = [kind for kind, *_ in cycles.get_device_types(bpy.context) if any(device.type == kind and device.meets_driver_requirement for device in cycles.get_device_list(kind))]
    assert found if backend is None else backend in found, f"Cycles finds no {backend or 'GPU'} on this machine, but {found}"
    cycles.compute_device_type = backend or found[0]
    if ray_tracing is not None:
        assign(cycles, metalrt="ON" if ray_tracing else "OFF", use_hiprt=ray_tracing, use_oneapirt=ray_tracing)


def assign(struct: object, /, **members: object) -> None:
    """Set members whose choices Blender registers as it starts, which its stubs leave out."""
    for name, value in members.items():
        setattr(struct, name, value)


def emission_plane(scene: bpy.types.Scene, /, *, size: float, name: str) -> tuple[bpy.types.Object, bpy.types.NodeSocketColor]:
    """Link a square of `size` that emits one color, and return it with the socket holding that color."""
    half = size / 2.0
    mesh = bpy.data.meshes.new(name)
    mesh.from_pydata(((-half, -half, 0.0), (half, -half, 0.0), (half, half, 0.0), (-half, half, 0.0)), (), ((0, 1, 2, 3),))
    material = bpy.data.materials.new(name)
    mesh.materials.append(material)
    tree = material.node_tree
    assert tree is not None
    tree.nodes.clear()
    emitter, output = (tree.nodes.new(kind.__name__) for kind in (bpy.types.ShaderNodeEmission, bpy.types.ShaderNodeOutputMaterial))
    tree.links.new(emitter.outputs[0], output.inputs["Surface"])
    color = emitter.inputs["Color"]
    assert isinstance(color, bpy.types.NodeSocketColor)
    plane = bpy.data.objects.new(name, mesh)
    scene.collection.objects.link(plane)
    return plane, color


def passthrough_sockets(tree: bpy.types.NodeTree, name: str, kind: type[bpy.types.NodeSocket], /) -> None:
    """Give a group one input and one output of the same name and socket type."""
    assign(tree.interface.new_socket(name, in_out="INPUT"), socket_type=kind.__name__)
    assign(tree.interface.new_socket(name, in_out="OUTPUT"), socket_type=kind.__name__)


def add_file_output(scene: bpy.types.Scene, directory: Path, /, *, file_name: str = "composite_####", exposure: float = 0.0) -> bpy.types.CompositorNodeOutputFile:
    """Write the composite of each render as a 32-bit RGBA EXR, brightened by `exposure` stops."""
    tree = bpy.data.node_groups.new("File Output", "CompositorNodeTree")
    assert tree is not None
    passthrough_sockets(tree, "Image", bpy.types.NodeSocketColor)
    kinds = (bpy.types.NodeGroupInput, bpy.types.CompositorNodeExposure, bpy.types.CompositorNodeOutputFile, bpy.types.NodeGroupOutput)
    source, brightened, output, result = (tree.nodes.new(kind.__name__) for kind in kinds)
    assert isinstance(output, bpy.types.CompositorNodeOutputFile)
    output.directory, output.file_name = str(directory), file_name
    output.format.media_type = "IMAGE"
    output.format.file_format, output.format.color_mode, output.format.color_depth = "OPEN_EXR", "RGBA", "32"
    output.file_output_items.clear()
    output.file_output_items.new("RGBA", "Image")
    stops = brightened.inputs["Exposure"]
    assert isinstance(stops, bpy.types.NodeSocketFloat)
    stops.default_value = exposure
    tree.links.new(source.outputs["Image"], brightened.inputs["Image"])
    for node in (output, result):
        tree.links.new(brightened.outputs["Image"], node.inputs["Image"])
    entry = scene.compositor_effects.new(tree.name)
    entry.node_group = tree
    entry.enable_for_render = True
    return output


def show_scene(scene: bpy.types.Scene, other: bpy.types.Scene, /) -> None:
    """Replace the picture of a scene with the render of another, through a Render Layers node of its compositor."""
    tree = bpy.data.node_groups.new("Other Scene", "CompositorNodeTree")
    assert tree is not None
    passthrough_sockets(tree, "Image", bpy.types.NodeSocketColor)
    source, result = (tree.nodes.new(kind.__name__) for kind in (bpy.types.CompositorNodeRLayers, bpy.types.NodeGroupOutput))
    assign(source, scene=other)
    tree.links.new(source.outputs["Image"], result.inputs["Image"])
    scene.compositor_effects.new(tree.name).node_group = tree


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["add_file_output", "assign", "emission_plane", "passthrough_sockets", "show_scene", "use_cycles"]
