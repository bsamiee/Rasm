"""Scene lighting placement calibrated against a flat diffuse white card."""

from functools import cache
import math
from pathlib import Path

import bpy
from mathutils import Matrix, Vector
import msgspec
import numpy
from numpy.typing import NDArray

from rasm.datablocks.rna.writes import write
from rasm.lighting_design.rigs.placement import PlacedRig, Rig
from rasm.lighting_design.rigs.skies import OvercastSky
from rasm.lighting_design.rigs.stated import shining
from rasm.lights.placement import place_rig, remove_rig
from rasm.mahak.rendering.cameras import SceneCamera
from rasm.mahak.rendering.cycles import add_plane, create_scene, render_region, SCENE_NAMESPACE
from rasm.mahak.views.frames import Frame
from rasm.mahak.views.lights import locate_sky
from rasm.mahak.views.regions import SurfaceRegion
from rasm.nodes.expressions.values import Expr
from rasm.rasters.color.colorimetry import Rgb
from rasm.rasters.color.processors import GRAY
from rasm.records.transactions import unwrap
from rasm.textures.materials.illumination import Lamp

# --- [OPERATIONS] -----------------------------------------------------------------------


def locate_region_skies(region: SurfaceRegion, folder: Path, /) -> SurfaceRegion:
    """Rewrites photographed sky paths on every frame in `region` to resolve under `folder`."""
    return msgspec.structs.replace(region, frames=tuple(msgspec.structs.replace(frame, rig=locate_sky(folder, frame.rig)) for frame in region.frames))


def apply_lighting(scene: bpy.types.Scene, frame: Frame, /) -> tuple[Lamp, ...]:
    """Places `frame`'s rig in `scene`, scaled to match `frame.white`, and returns native shader lamps."""
    slope = frame.slope or 0.0
    placed = _place_rig(scene, frame.rig, slope, 0.5 * math.hypot(*frame.extent), numpy.divide(frame.white, _measure_white_card(frame.rig, slope)))
    turn = Matrix.Rotation(math.radians(90.0 - slope), 3, "X")

    def to_lamp(color: Rgb, power: float, temperature: float | None = None, direction: tuple[float, float, float] | None = None, /) -> Lamp:
        red, green, blue = numpy.multiply(color, shining(temperature or 0.0, (1.0, 1.0, 1.0))).tolist()
        return Lamp((red * power, green * power, blue * power), temperature or 0.0, direction)

    def rotate(direction: tuple[float, float, float], /) -> tuple[float, float, float]:
        right, up, out = turn @ Vector(direction)
        return right, up, out

    sky = () if placed.sky is None else (to_lamp(placed.sky.color, math.pi * placed.strength, placed.sky.temperature if isinstance(placed.sky, OvercastSky) else None),)
    return (*sky, *(to_lamp(held.light.color, held.irradiance, held.light.temperature, rotate(held.light.direction)) for held in placed.lights))


@cache
def _measure_white_card(rig: Rig, slope: float, /) -> Rgb:
    scene = create_scene("card")
    add_plane(scene, "card", 1.0, Expr.of(bpy.types.ShaderNodeBsdfDiffuse, (GRAY, GRAY, GRAY, 1.0)))
    _place_rig(scene, msgspec.structs.replace(rig, cards=()), slope, 1.0, numpy.ones(3))
    angle = math.radians(slope)
    normal = 0.0, math.cos(angle), math.sin(angle)
    behind = rig.sky is None and all(math.sumprod(normal, light.direction) < 0.0 for light in rig.lights)
    SceneCamera(size=(16, 16), width=1.0, elevation=math.radians(-90.0 if behind else 90.0), target=(0.0, 0.0), away=3.0, nearness=0.0).attach_to(scene)
    light, _ = render_region(scene, ((0, 16), (0, 16)))
    red, green, blue = numpy.maximum(light.mean((0, 1)) / GRAY, 1e-6).tolist()
    unwrap(remove_rig(scene, namespace=SCENE_NAMESPACE))
    bpy.data.batch_remove(ids=(scene,))
    return red, green, blue


def _place_rig(scene: bpy.types.Scene, rig: Rig, slope: float, radius: float, gain: NDArray[numpy.float64], /) -> PlacedRig:
    red, green, blue = (2.0**rig.exposure * gain).tolist()
    standing = unwrap(place_rig(scene, rig, namespace=SCENE_NAMESPACE, radius=radius, pose=Matrix.Rotation(math.radians(90.0 - slope), 4, "X"), gel=(red, green, blue)))
    if rig.sky is not None and (world := scene.world) is not None:
        unwrap(write(world, {"cycles.sampling_method": {OvercastSky: "NONE"}.get(type(rig.sky), "AUTOMATIC")}))
    return standing.placed
