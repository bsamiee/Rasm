"""Scenes that Cycles renders apart from each other, what stands in them and the light their cameras take in."""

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
BOUND: Final = 0.6 * NormalDist().inv_cdf(0.5 + 0.5 ** (10.0 / 9.0)) * (float(srgb_eotf(srgb_oetf(GRAY) + 4.0 / 255.0)) - GRAY) / math.sqrt(3.0 * GRAY)
"""Threshold for about four steps of eight bits of noise at middle gray, as a photograph at low sensitivity holds, rising to six at the bend of the sRGB curve and near white.

Cycles divides the error of all three primaries by their sum above one and its square root below. It takes five
times the threshold as its limit. With independent pixels and normal errors, half the squares of nine pixels
fall within it together at this noise. Reaching the sample ceiling can leave more.
"""

# --- [OPERATIONS] -----------------------------------------------------------------------


def staged(name: str, /) -> bpy.types.Scene:
    """Makes an empty scene that Cycles samples to one error everywhere, from twice `CHECKED` samples a pixel up to `MOST`.

    A path of any kind can turn 256 times, as many as Cycles gives one below a skin. By default it stops one after 5 in a cloudy
    body or off matte walls, which leaves opal glass dark. Elsewhere paths end by their light long before that.

    Its usual blur of a clear face behind a matte or cloudy place stays, as only through it does a lamp as small as the sun
    light what lies behind glass. Its usual cut at ten whites stays too. A path that meets the sun by chance adds 45 whites to one
    pixel in 50.

    Returns:
        The scene, its layer counting the samples of each pixel.
    """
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
                **{f"cycles.{kind}_bounces": 256 for kind in ("max", "diffuse", "glossy", "transmission", "volume", "transparent_max")},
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
    """Renders columns and rows of the picture a scene's camera takes.

    Cycles states samples as shares of the most any pixel took. Both are whole rounds of `CHECKED` and two at least, so the shares tell how many rounds those are.

    Returns:
        Light in linear Rec.709, and the samples of each pixel, the fewest its shares allow where every pixel took as many.
    """
    size, ((left, right), (top, bottom)) = (scene.render.resolution_x, scene.render.resolution_y), part
    region = None if part == ((0, size[0]), (0, size[1])) else pixel_region((left, size[1] - bottom, right - left, bottom - top), size)
    (file,) = unwrap(render(scene, RenderCall(write=True, region=region), namespace=NAMESPACE))
    stored, layer = unwrap(Multilayer.read(Path(file.path))), scene.view_layers[0].name
    light, shares = (unwrap(stored.picked((f"{layer}.{name}",), channels)) for name, channels in (("Combined", ("R", "G", "B")), ("Debug Sample Count", ("X",))))
    rounds = math.lcm(*(Fraction(share).limit_denominator(MOST // CHECKED).denominator for share in numpy.unique(shares).tolist()))
    return light, shares * CHECKED * rounds * math.ceil(2 / round(rounds * float(shares.min())))
