"""Scenes that Cycles renders apart from each other, what stands in them and the files their pictures lie in."""

from collections.abc import Mapping
from pathlib import Path
from types import MappingProxyType
from typing import Final

import bpy
import numpy

from rasm.datablocks.meshes import write_mesh
from rasm.datablocks.objects import create_object
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.mahak.rendering.bodies import Box
from rasm.materials.surfaces.outputs import install_surface
from rasm.nodes.expressions.values import Input
from rasm.records.transactions import unwrap
from rasm.render.execution.render import render, RenderCall
from rasm.render.resolution.framing import pixel_region

# --- [VALUES] ---------------------------------------------------------------------------

NAMESPACE: Final = "window"

# --- [OPERATIONS] -----------------------------------------------------------------------


def staged(name: str, settings: Mapping[str, Value] = MappingProxyType({}), /) -> bpy.types.Scene:
    """Makes an empty scene that Cycles samples alike wherever a part of a picture lies, its pictures without dither or tone mapping unless `settings` say otherwise."""
    scene = bpy.data.scenes.new(name)
    usual: Mapping[str, Value] = {
        "render.engine": "CYCLES",
        "render.dither_intensity": 0.0,
        "render.filepath": f"{bpy.app.tempdir}{name}",
        "render.resolution_percentage": 100,
        "render.use_crop_to_border": True,
        "render.image_settings.color_mode": "RGB",
        "display_settings.display_device": "sRGB",
        "view_settings.view_transform": "Standard",
        "cycles.device": "CPU",
        "cycles.samples": 64,
        "cycles.use_adaptive_sampling": False,
        "cycles.use_denoising": False,
    }
    unwrap(write(scene, {**usual, **settings}))
    return scene


def square(scene: bpy.types.Scene, name: str, side: float, surface: Input, /) -> bpy.types.Object:
    """Lays a flat square around the origin of a scene, facing up, `side` meters from its middle to an edge."""
    mesh = bpy.data.meshes.new(name)
    unwrap(write_mesh(mesh, side * numpy.array(((-1.0, -1.0, 0.0), (1.0, -1.0, 0.0), (1.0, 1.0, 0.0), (-1.0, 1.0, 0.0))), ((0, 1, 2, 3),)))
    mesh.materials.append(unwrap(install_surface(name, {"surface": surface}, NAMESPACE)))
    return unwrap(create_object(name, mesh, scene.collection))


def traced(scene: bpy.types.Scene, part: Box, /) -> Path:
    """Renders the columns and rows of a part of the picture a scene's camera takes, and answers the file they lie in until the next part."""
    size, ((left, right), (top, bottom)) = (scene.render.resolution_x, scene.render.resolution_y), part
    region = None if part == ((0, size[0]), (0, size[1])) else pixel_region((left, size[1] - bottom, right - left, bottom - top), size)
    (file,) = unwrap(render(scene, RenderCall(write=True, region=region), namespace=NAMESPACE))
    return Path(file.path)
