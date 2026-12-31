"""Isolated Cycles scene setup, reference planes, and adaptive tiled rendering."""

from fractions import Fraction
import math
from pathlib import Path
from statistics import NormalDist
from typing import Final

import bpy
import numpy
from numpy.typing import NDArray

from rasm.datablocks.meshes import write_mesh
from rasm.datablocks.objects import create_object
from rasm.datablocks.rna.writes import write
from rasm.mahak.rendering.meshes import Box
from rasm.materials.surfaces.outputs import install_surface
from rasm.nodes.expressions.values import Input
from rasm.rasters.color.colorimetry import srgb_eotf, srgb_oetf
from rasm.rasters.color.processors import GRAY
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.transactions import unwrap
from rasm.render.execution.render import render, RenderCall
from rasm.render.resolution.framing import pixel_region

# --- [VALUES] ---------------------------------------------------------------------------

SCENE_NAMESPACE: Final = "window"

_MAX_SAMPLES: Final = 1024
_MIN_SAMPLES: Final = 16
_NOISE_THRESHOLD: Final = 0.6 * NormalDist().inv_cdf(0.5 + 0.5 ** (10.0 / 9.0)) * (float(srgb_eotf(srgb_oetf(GRAY) + 4.0 / 255.0)) - GRAY) / math.sqrt(3.0 * GRAY)

# --- [OPERATIONS] -----------------------------------------------------------------------


def create_scene(name: str, /) -> bpy.types.Scene:
    """Creates a Cycles scene configured for adaptive sampling up to 1,024 samples and 256 bounces."""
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
                "cycles.samples": _MAX_SAMPLES,
                "cycles.adaptive_threshold": _NOISE_THRESHOLD,
                "cycles.adaptive_min_samples": _MIN_SAMPLES,
                "cycles.use_denoising": False,
                **{f"cycles.{kind}_bounces": 256 for kind in ("max", "diffuse", "glossy", "transmission", "volume", "transparent_max")},
            },
        )
    )
    unwrap(write(scene.view_layers[0], {"cycles.pass_debug_sample_count": True}))
    return scene


def add_plane(scene: bpy.types.Scene, name: str, half_size: float, surface: Input, /) -> bpy.types.Object:
    """Adds a square plane of radius `half_size` meters around the origin facing +Z."""
    mesh = bpy.data.meshes.new(name)
    unwrap(write_mesh(mesh, half_size * numpy.array(((-1.0, -1.0, 0.0), (1.0, -1.0, 0.0), (1.0, 1.0, 0.0), (-1.0, 1.0, 0.0))), ((0, 1, 2, 3),)))
    mesh.materials.append(unwrap(install_surface(name, {"surface": surface}, SCENE_NAMESPACE)))
    return unwrap(create_object(name, mesh, scene.collection))


def render_region(scene: bpy.types.Scene, part: Box, /) -> tuple[NDArray[numpy.float32], NDArray[numpy.float32]]:
    """Renders pixel region `part`, returning linear Rec.709 RGB and per-pixel sample counts."""
    size, ((left, right), (top, bottom)) = (scene.render.resolution_x, scene.render.resolution_y), part
    region = None if part == ((0, size[0]), (0, size[1])) else pixel_region((left, size[1] - bottom, right - left, bottom - top), size)
    (file,) = unwrap(render(scene, RenderCall(write=True, region=region), namespace=SCENE_NAMESPACE))
    stored, layer = unwrap(Multilayer.read(Path(file.path))), scene.view_layers[0].name
    light, shares = (unwrap(stored.picked((f"{layer}.{name}",), channels)) for name, channels in (("Combined", ("R", "G", "B")), ("Debug Sample Count", ("X",))))
    rounds = math.lcm(*(Fraction(share).limit_denominator(_MAX_SAMPLES // _MIN_SAMPLES).denominator for share in numpy.unique(shares).tolist()))
    return light, shares * _MIN_SAMPLES * rounds * math.ceil(2 / round(rounds * float(shares.min())))
