"""Scenes that Cycles renders apart from each other, what stands in them and the light their cameras take in."""

import math
from pathlib import Path
from typing import Final

import bpy
import numpy
from numpy.typing import NDArray

from rasm.datablocks.meshes import write_mesh
from rasm.datablocks.objects import create_object
from rasm.datablocks.rna.writes import write
from rasm.mahak.rendering.bodies import Box
from rasm.materials.surfaces.outputs import install_surface
from rasm.nodes.expressions.values import Input
from rasm.rasters.color.colorimetry import srgb_eotf, srgb_oetf
from rasm.rasters.color.processors import GRAY
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.transactions import unwrap
from rasm.render.execution.render import render, RenderCall
from rasm.render.resolution.framing import pixel_region

# --- [VALUES] ---------------------------------------------------------------------------

NAMESPACE: Final = "window"
MOST: Final = 1024
CHECKED: Final = 16
BOUND: Final = 0.6 * (float(srgb_eotf(srgb_oetf(GRAY) + 0.5 / 255.0)) - GRAY) / math.sqrt(3.0 * GRAY)
"""Threshold at which the error of a mid gray is half a step of eight bits. Cycles takes the error of all three primaries over the root of their sum, and five times the threshold as its limit."""

# --- [OPERATIONS] -----------------------------------------------------------------------


def staged(name: str, /) -> bpy.types.Scene:
    """Makes an empty scene that Cycles samples until every pixel is as sure as any other, wherever a part of a picture lies, from twice `CHECKED` samples up to `MOST`."""
    scene = bpy.data.scenes.new(name)
    unwrap(
        write(
            scene,
            {
                "render.engine": "CYCLES",
                "render.filepath": f"{bpy.app.tempdir}{name}",
                "render.use_crop_to_border": True,
                "render.image_settings.media_type": "MULTI_LAYER_IMAGE",
                "render.image_settings.color_depth": "32",
                "cycles.samples": MOST,
                "cycles.adaptive_threshold": BOUND,
                "cycles.adaptive_min_samples": CHECKED,
                "cycles.use_denoising": False,
            },
        )
    )
    unwrap(write(scene.view_layers[0], {"cycles.pass_debug_sample_count": True}))
    return scene


def square(scene: bpy.types.Scene, name: str, side: float, surface: Input, /) -> bpy.types.Object:
    """Lays a flat square around the origin of a scene, facing up, `side` meters from its middle to an edge."""
    mesh = bpy.data.meshes.new(name)
    unwrap(write_mesh(mesh, side * numpy.array(((-1.0, -1.0, 0.0), (1.0, -1.0, 0.0), (1.0, 1.0, 0.0), (-1.0, 1.0, 0.0))), ((0, 1, 2, 3),)))
    mesh.materials.append(unwrap(install_surface(name, {"surface": surface}, NAMESPACE)))
    return unwrap(create_object(name, mesh, scene.collection))


def traced(scene: bpy.types.Scene, part: Box, /) -> tuple[NDArray[numpy.float32], NDArray[numpy.float32]]:
    """Renders the columns and rows of a part of the picture a scene's camera takes.

    Cycles states the samples of a pixel as a share of the most any took. They grow by `CHECKED` from twice that on, so
    the least step between two shares tells how many the most are.

    Returns:
        Its light in linear Rec.709, and the samples each pixel took.
    """
    size, ((left, right), (top, bottom)) = (scene.render.resolution_x, scene.render.resolution_y), part
    region = None if part == ((0, size[0]), (0, size[1])) else pixel_region((left, size[1] - bottom, right - left, bottom - top), size)
    (file,) = unwrap(render(scene, RenderCall(write=True, region=region), namespace=NAMESPACE))
    stored, layer = unwrap(Multilayer.read(Path(file.path))), scene.view_layers[0].name
    light, shares = (unwrap(stored.picked((f"{layer}.{name}",), channels)) for name, channels in (("Combined", ("R", "G", "B")), ("Debug Sample Count", ("X",))))
    levels = numpy.unique(shares)
    return light, shares * CHECKED / numpy.diff(levels, prepend=0.5 * levels[0]).min()
