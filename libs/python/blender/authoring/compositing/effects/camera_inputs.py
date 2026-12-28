"""Camera framing and physical scale carried through compositor inputs."""

from functools import partial
from typing import Final, Self

import bpy
import msgspec
import OpenImageIO

from rasm.addons.lifecycle.identity import Identity
from rasm.compositing.effects.inputs import DerivedInputs, entry_values
from rasm.datablocks.rna.units import length_scale
from rasm.datablocks.rna.values import Value
from rasm.nodes.interfaces.ports import Socket
from rasm.rasters.geometry.frames import Rectangle
from rasm.records.faults import Outcome, typed
from rasm.records.fields import Identifier
from rasm.render_outputs.framing.overscan import FrameSize

# --- [VALUES] ---------------------------------------------------------------------------

FRAME_ASPECT: Final = Socket(key="frame_aspect", kind=bpy.types.NodeSocketFloat, description="Pixel aspect", hide_in_modifier=True, default_value=1.0)
FRAME_SCALE: Final = Socket(key="frame_scale", kind=bpy.types.NodeSocketFloat, description="Camera share of overscan", hide_in_modifier=True, default_value=1.0)
FRAME_METERS: Final = Socket(key="frame_meters", kind=bpy.types.NodeSocketFloat, description="Meters per Blender unit", hide_in_modifier=True, default_value=1.0)
FRAME: Final = (FRAME_ASPECT, FRAME_SCALE, FRAME_METERS)

# --- [TYPES] ----------------------------------------------------------------------------


class CameraFrame(msgspec.Struct, frozen=True, kw_only=True):
    """Pixel aspect, camera share of overscan, and meters per Blender unit, held by the hidden frame inputs."""

    aspect: float = 1.0
    scale: float = 1.0
    meters: float

    @property
    def values(self) -> dict[Identifier, Value]:
        """Frame input values by socket key."""
        return {FRAME_ASPECT.key: self.aspect, FRAME_SCALE.key: self.scale, FRAME_METERS.key: self.meters}

    @classmethod
    def read(cls, identity: Identity, entry: bpy.types.SceneCompositorEffect) -> Outcome[Self]:
        """Reads the frame inputs of an entry."""
        return entry_values(identity, entry, (socket.key for socket in FRAME), partial(typed, float)).map(
            lambda read: cls(aspect=read[FRAME_ASPECT.key], scale=read[FRAME_SCALE.key], meters=read[FRAME_METERS.key])
        )

    @classmethod
    def of(cls, identity: Identity, scene: bpy.types.Scene) -> Outcome[Self]:
        """Reads the pixel aspect, overscan camera share, and unit scale of a scene under the extension's frame size settings."""
        render = scene.render
        return (
            FrameSize()
            .bound(identity)
            .bind(lambda framed: framed.base(scene))
            .map(
                lambda base: cls(
                    aspect=render.pixel_aspect_x / render.pixel_aspect_y,
                    scale=base.map(lambda original: original.size[0] / render.resolution_x).default_value(1.0),
                    meters=length_scale(scene.unit_settings),
                )
            )
        )

    def window(self, spec: OpenImageIO.ImageSpec) -> tuple[Rectangle, tuple[float, float]]:
        """Maps captured data window into original camera coordinates."""
        greater = max(spec.full_width * self.aspect, spec.full_height) * self.scale
        margin = (1.0 - self.scale) / 2.0
        return (
            Rectangle(
                left=(spec.x - spec.full_x - margin * spec.full_width) * self.aspect / greater,
                bottom=(spec.full_y + spec.full_height - spec.y - spec.height - margin * spec.full_height) / greater,
                right=(spec.x + spec.width - spec.full_x - margin * spec.full_width) * self.aspect / greater,
                top=(spec.full_y + spec.full_height - spec.y - spec.full_height * margin) / greater,
            ),
            (spec.full_width * self.scale * self.aspect / greater, spec.full_height * self.scale / greater),
        )


# --- [COMPOSITION] ----------------------------------------------------------------------

FRAMING: Final = DerivedInputs(
    of=lambda identity, scene, _entry: CameraFrame.of(identity, scene).map(lambda frame: frame.values),
    sockets=FRAME,
    reads=(
        *((bpy.types.RenderSettings, bpy.types.RenderSettings.bl_rna.properties[name]) for name in ("pixel_aspect_x", "pixel_aspect_y", "resolution_x", "resolution_y", "resolution_percentage")),
        *((bpy.types.UnitSettings, bpy.types.UnitSettings.bl_rna.properties[name]) for name in ("system", "scale_length")),
    ),
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FRAME_ASPECT", "FRAME_METERS", "FRAME_SCALE", "FRAMING", "CameraFrame"]
