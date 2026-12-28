"""The light of a picture, brought to what a white card lying in the plane is stated to read in it."""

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
from rasm.mahak.rendering.cameras import Camera
from rasm.mahak.rendering.stages import NAMESPACE, square, staged, traced
from rasm.mahak.views.frames import Frame
from rasm.mahak.views.lights import locate_sky
from rasm.mahak.views.regions import SurfaceRegion
from rasm.nodes.expressions.values import Expr
from rasm.rasters.color.colorimetry import Rgb
from rasm.rasters.color.processors import GRAY
from rasm.records.transactions import unwrap
from rasm.textures.materials.illumination import Lamp

# --- [OPERATIONS] -----------------------------------------------------------------------


def located(window: SurfaceRegion, folder: Path, /) -> SurfaceRegion:
    """Finds the photographed skies of a window's pictures in a folder of this machine."""
    return msgspec.structs.replace(window, frames=tuple(msgspec.structs.replace(frame, rig=locate_sky(folder, frame.rig)) for frame in window.frames))


def lit(scene: bpy.types.Scene, frame: Frame, /) -> tuple[Lamp, ...]:
    """Lights a scene as a picture was taken, in place of the last light, so that a white card lying in the plane reads what the picture states."""
    slope = frame.slope or 0.0
    placed = _stood(scene, frame.rig, slope, 0.5 * math.hypot(*frame.extent), numpy.divide(frame.white, _carded(frame.rig, slope)))

    turn = Matrix.Rotation(math.radians(90.0 - slope), 3, "X")

    def lamp(color: Rgb, power: float, temperature: float | None = None, direction: tuple[float, float, float] | None = None, /) -> Lamp:
        red, green, blue = numpy.multiply(color, shining(temperature or 0.0, (1.0, 1.0, 1.0))).tolist()
        return Lamp((red * power, green * power, blue * power), temperature or 0.0, direction)

    def toward(direction: tuple[float, float, float], /) -> tuple[float, float, float]:
        right, up, out = turn @ Vector(direction)
        return right, up, out

    sky = () if placed.sky is None else (lamp(placed.sky.color, math.pi * placed.strength, placed.sky.temperature if isinstance(placed.sky, OvercastSky) else None),)
    return (*sky, *(lamp(held.light.color, held.irradiance, held.light.temperature, toward(held.light.direction)) for held in placed.lights))


@cache
def _carded(rig: Rig, slope: float, /) -> Rgb:
    """Reads what a white card lying in the plane shows in a light without its flags, its face to the lamps, from a gray one."""
    scene = staged("card")
    square(scene, "card", 1.0, Expr.of(bpy.types.ShaderNodeBsdfDiffuse, (GRAY, GRAY, GRAY, 1.0)))
    _stood(scene, msgspec.structs.replace(rig, cards=()), slope, 1.0, numpy.ones(3))
    angle = math.radians(slope)
    normal = 0.0, math.cos(angle), math.sin(angle)
    behind = rig.sky is None and all(math.sumprod(normal, light.direction) < 0.0 for light in rig.lights)
    Camera(size=(16, 16), width=1.0, elevation=math.radians(-90.0 if behind else 90.0), target=(0.0, 0.0), away=3.0, nearness=0.0).placed(scene)
    light, _ = traced(scene, ((0, 16), (0, 16)))
    red, green, blue = numpy.maximum(light.mean((0, 1)) / GRAY, 1e-6).tolist()
    unwrap(remove_rig(scene, namespace=NAMESPACE))
    bpy.data.batch_remove(ids=(scene,))
    return red, green, blue


def _stood(scene: bpy.types.Scene, rig: Rig, slope: float, radius: float, gain: NDArray[numpy.float64], /) -> PlacedRig:
    """Stands a rig around a thing of a radius in meters that leans from level by some degrees, its light times a gain for each primary.

    A sky without a bright place is met by the rays a surface sends out alone. Aiming at it as well takes 3.6 times the samples for the same noise on a lying card.

    Returns:
        Lamps and sky at the irradiance and color placed around the subject.
    """
    red, green, blue = (2.0**rig.exposure * gain).tolist()
    standing = unwrap(place_rig(scene, rig, namespace=NAMESPACE, radius=radius, pose=Matrix.Rotation(math.radians(90.0 - slope), 4, "X"), gel=(red, green, blue)))
    if rig.sky is not None and (world := scene.world) is not None:
        unwrap(write(world, {"cycles.sampling_method": {OvercastSky: "NONE"}.get(type(rig.sky), "AUTOMATIC")}))
    return standing.placed
