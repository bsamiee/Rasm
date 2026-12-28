"""The light of a picture, brought to what a white card lying in the plane is stated to read in it."""

from functools import cache
import math
from pathlib import Path

import bpy
from mathutils import Matrix
import msgspec
import PyOpenColorIO

from rasm.lighting_design.rigs.placement import Rig
from rasm.lights.placement import place_rig, remove_rig
from rasm.mahak.rendering.cameras import Camera
from rasm.mahak.rendering.stages import NAMESPACE, square, staged, traced
from rasm.mahak.views.frames import Frame
from rasm.mahak.views.lights import housed
from rasm.mahak.views.windows import Window
from rasm.nodes.expressions.values import Expr
from rasm.rasters.color.colorimetry import Rgb
from rasm.rasters.color.processors import GRAY
from rasm.rasters.files.images import read_file
from rasm.records.transactions import unwrap

# --- [OPERATIONS] -----------------------------------------------------------------------


def located(window: Window, folder: Path, /) -> Window:
    """Finds the photographed skies of a window's pictures in a folder of this machine."""
    return msgspec.structs.replace(window, frames=tuple(msgspec.structs.replace(frame, rig=housed(folder, frame.rig)) for frame in window.frames))


def lit(scene: bpy.types.Scene, frame: Frame, /) -> None:
    """Lights a scene as a picture was taken, in place of the last light, so that a white card lying in the plane reads what the picture states."""
    red, green, blue = (stated / max(read, 1e-6) for stated, read in zip(frame.white, _carded(frame.rig, frame.slope), strict=True))
    _stood(scene, frame.rig, frame.slope, 0.5 * math.hypot(*frame.extent), (red, green, blue))


@cache
def _carded(rig: Rig, slope: float, /) -> Rgb:
    """Reads what a white card lying in the plane shows in a light without its flags, its face to the lamps, from a gray one."""
    scene = staged("card", {"render.image_settings.file_format": "OPEN_EXR", "render.image_settings.color_depth": "32"})
    square(scene, "card", 1.0, Expr.of(bpy.types.ShaderNodeBsdfDiffuse, (GRAY, GRAY, GRAY, 1.0)))
    _stood(scene, msgspec.structs.replace(rig, cards=()), slope, 1.0, (1.0, 1.0, 1.0))
    behind = rig.sky is None and all(light.elevation < 0.0 for light in rig.lights)
    Camera(size=(16, 16), width=1.0, elevation=math.radians(-90.0 if behind else 90.0), target=(0.0, 0.0), away=3.0, nearness=0.0).placed(scene)
    card = unwrap(read_file(traced(scene, ((0, 16), (0, 16))), PyOpenColorIO.GetCurrentConfig(), colorspace=PyOpenColorIO.ROLE_DATA))
    red, green, blue = (card.pixels.mean((0, 1)) / GRAY).tolist()
    unwrap(remove_rig(scene, namespace=NAMESPACE))
    bpy.data.batch_remove(ids=(scene,))
    return red, green, blue


def _stood(scene: bpy.types.Scene, rig: Rig, slope: float, radius: float, gain: Rgb, /) -> None:
    """Stands a rig around a thing of a radius in meters that leans from level by some degrees, its light times a gain for each primary."""
    red, green, blue = (2.0**rig.exposure * share for share in gain)
    unwrap(place_rig(scene, rig, namespace=NAMESPACE, radius=radius, pose=Matrix.Rotation(math.radians(90.0 - slope), 4, "X"), gel=(red, green, blue)))
