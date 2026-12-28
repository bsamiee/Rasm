"""Overscan setting of a scene, render border commands, and the sizes Blender's own panels leave out."""

from typing import Annotated, ClassVar, Final

from bl_ui.properties_output import RENDER_PT_format, RENDER_PT_frame_range
import bpy
from expression import option
import msgspec

from rasm.addons.addon import Addon
from rasm.addons.layout.items import Label
from rasm.addons.lifecycle.callbacks import Handler
from rasm.addons.menus import Append
from rasm.addons.operators.operator import Call, Operator
from rasm.addons.operators.results import Finished, OperatorResult
from rasm.addons.registration.declarations import Declaration, Declarations
from rasm.addons.settings.attachments import Attachment
from rasm.datablocks.rna.conditions import Count, Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import context_member
from rasm.rasters.frames import Rectangle
from rasm.records.faults import accumulated, Outcome
from rasm.records.fields import Identifier
from rasm.render.resolution.overscan import add_overscan, remove_overscan
from rasm.render.resolution.regions import Framing, projected_region, RenderRegion

# --- [VALUES] ---------------------------------------------------------------------------

CAMERA_VIEW: Final = Equals(descriptor=Descriptor(root=bpy.types.RegionView3D, prop=bpy.types.RegionView3D.bl_rna.properties["view_perspective"]), accepted=("CAMERA",))

# --- [TYPES] ----------------------------------------------------------------------------


class Overscan(bpy.types.PropertyGroup):
    """Overscan a whole-frame render grows by."""

    overscan: Annotated[float, bpy.props.FloatProperty(name="Overscan", description="Share of frame side added past each edge, camera widened to keep view", min=0.0, soft_max=0.25, precision=3)]


# --- [OPERATIONS] -----------------------------------------------------------------------


def _bordered(scene: bpy.types.Scene, region: Rectangle, /) -> Outcome[OperatorResult]:
    framing = msgspec.structs.replace(Framing.of(scene.render), extent=RenderRegion(region=region, crop=scene.render.use_crop_to_border))
    return Finished.of(framing.snapshot(scene.render.ppm_base).apply(scene.render), unchanged="Render region covers area", reports=(("INFO", "Render region set"),))


@Operator.of(condition=CAMERA_VIEW)
def camera_border(call: Call) -> Outcome[OperatorResult]:
    """Set render region to camera frame."""
    return context_member(call.context, bpy.types.Scene).bind(lambda scene: _bordered(scene, Rectangle()))


@Operator.of(condition=CAMERA_VIEW & Count(collection=Descriptor(root=bpy.types.ViewLayer, owner="objects", prop=bpy.types.LayerObjects.bl_rna.properties["selected"])))
def selection_border(call: Call) -> Outcome[OperatorResult]:
    """Set render region to selection bounds in camera view."""
    return context_member(call.context, bpy.types.Scene).bind(lambda scene: projected_region(scene, call.context.selected_objects).bind(lambda region: _bordered(scene, region)))


def _rendered_size(addon: Addon, context: bpy.types.Context, /) -> list[str]:
    framing = option.of_optional(context.scene).bind(lambda scene: addon.log.to_option(FrameSize.framing(addon, scene)))
    return framing.map(lambda held: "{} x {} px rendered".format(*held.pixels())).to_list()


def _durations(_addon: Addon, context: bpy.types.Context, /) -> list[str]:
    return [
        ", ".join(
            f"{label} {bpy.utils.smpte_from_frame(end - start + 1)}, {end - start + 1} frames"
            for label, start, end in (("Total", scene.frame_start, scene.frame_end), ("Preview", scene.frame_preview_start, scene.frame_preview_end))[: 1 + scene.use_preview_range]
        )
        for scene in option.of_optional(context.scene).to_list()
    ]


# --- [COMPOSITION] ----------------------------------------------------------------------


class FrameSize(msgspec.Struct, frozen=True, kw_only=True):
    """Overscan a scene stores, commands for its render border, and the pixels and length of a render under Blender's format and frame range settings."""

    key: ClassVar[Identifier] = "framing"
    attachment: ClassVar[Attachment[Overscan]] = Attachment(key=key, form=Overscan, owner=bpy.types.Scene)
    prerequisites: ClassVar[tuple[Declaration, ...]] = (attachment,)
    camera_border: ClassVar[Operator] = camera_border
    selection_border: ClassVar[Operator] = selection_border

    @staticmethod
    def framing(addon: Addon, scene: bpy.types.Scene, /) -> Outcome[Framing]:
        """Returns the framing a scene renders with its overscan."""
        return FrameSize.attachment.read(addon, scene).map(lambda held: Framing.of(scene.render, held.overscan))

    @staticmethod
    def grow(addon: Addon, scene: bpy.types.Scene, /) -> Outcome[Framing]:
        """Grows a scene by its overscan until `remove_overscan`."""
        return FrameSize.attachment.read(addon, scene).bind(lambda held: add_overscan(scene, held.overscan, addon.manifest.id))

    def declarations(self, addon: Addon, /) -> Declarations:
        """Registers the commands and readings, and gives scenes back their frame after a session that ended in a render."""
        return (
            self.camera_border,
            self.selection_border,
            Append(target=RENDER_PT_format, items=(Label(_rendered_size),)),
            Append(target=RENDER_PT_frame_range, items=(Label(_durations),)),
            Handler(bpy.app.handlers.load_post, lambda: accumulated(remove_overscan(scene, addon.manifest.id) for scene in bpy.data.scenes).map(lambda _: None)),
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FrameSize"]
