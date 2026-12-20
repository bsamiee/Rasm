"""Scene overscan state, camera framing, and render border commands."""

from functools import partial
from typing import Annotated, ClassVar, Final

from bl_ui.properties_output import RENDER_PT_format, RENDER_PT_frame_range
import bpy
from bpy_extras.object_utils import world_to_camera_view
from expression import NOTHING, Ok, Option, option, Some
from mathutils import Vector
import msgspec
import numpy

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Empty, Operator
from rasm.addons.commands.results import Answer, answered
from rasm.addons.lifecycle.callbacks import UnitHandler
from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions, Registrable
from rasm.addons.settings.attachments import Attached, Attachment
from rasm.datablocks.errors import HostReason
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.conditions import Count, Setting
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.edits import assigned
from rasm.datablocks.rna.paths import rooted
from rasm.datablocks.snapshots.recovery import Recovery
from rasm.datablocks.snapshots.restoration import BeforeAfter
from rasm.datablocks.snapshots.storage import Stored
from rasm.editors.elements.menus import Append
from rasm.editors.layout.text import Label
from rasm.rasters.geometry.frames import Raster, Region
from rasm.records.faults import accumulated, Fault, joined, Outcome, paired
from rasm.render_outputs.framing.regions import Extents, Framing, RenderRegion, Whole
from rasm.scene_editing.cameras.framing import widened
from rasm.scene_editing.cameras.views import render_cameras

CAMERA_VIEW: Final = Setting(descriptor=Descriptor(root=bpy.types.RegionView3D, prop=bpy.types.RegionView3D.bl_rna.properties["view_perspective"]), accepted=("CAMERA",))


class Grown(msgspec.Struct, frozen=True, kw_only=True):
    """Original framing and native values around overscan writes."""

    base: Framing
    ends: BeforeAfter


class Overscan(bpy.types.PropertyGroup):
    """Overscan a whole-frame render grows by."""

    overscan: Annotated[float, bpy.props.FloatProperty(name="Overscan", description="Share of frame side added past each edge, camera widened to keep view", min=0.0, soft_max=0.25, precision=3)]


class Framed(msgspec.Struct, frozen=True, kw_only=True):
    """Overscan attachment and stored pre-render state."""

    # --- [STATE]

    attached: Attached[Overscan]
    recovery: Recovery[Grown]

    # --- [VALUES]

    def read(self, scene: bpy.types.Scene, extent: Option[Extents] = NOTHING) -> Framing:
        """Reads native framing and attached overscan, `extent` in place of the native one when given."""
        return extent.map(lambda held: msgspec.structs.replace(Framing.of(scene.render), extent=held)).default_with(lambda: Framing.of(scene.render, self.attached.struct(scene).overscan))

    def written(self, scene: bpy.types.Scene, framing: Framing) -> Outcome[None]:
        """Writes native and attached framing, keeping density unit."""
        return paired(
            framing.snapshot(scene.render.ppm_base).apply(scene.render).outcome,
            assigned(self.attached.struct(scene), {("overscan",): framing.extent.overscan}) if isinstance(framing.extent, Whole) else Ok(None),
        ).map(lambda _: None)

    # --- [RENDER_SCOPE]

    def base(self, scene: bpy.types.Scene) -> Outcome[Option[Framing]]:
        """Returns original camera framing, Nothing outside a grown render."""
        return self.recovery.stored.read(scene).map(lambda held: held.map(lambda grown: grown.base))

    def rasters(self, scene: bpy.types.Scene) -> Outcome[tuple[Raster, Raster]]:
        """Reads native initial render pixels in the original camera domain retained during overscan."""
        current = Framing.of(scene.render)
        return self.recovery.stored.read(scene).bind(lambda held: current.rendered().map(lambda _: current.rasters(held.map(lambda grown: grown.base).default_value(current))))

    def grown(self, scene: bpy.types.Scene) -> Outcome[tuple[Framing, tuple[int, int]]]:
        """Grows overscan, recording render and camera writes."""

        def grow(held: Option[Grown]) -> Outcome[tuple[Framing, tuple[int, int]]]:
            base = self.read(scene, Some(Whole()) if held.is_some() else NOTHING)

            def wrote(formed: tuple[Framing, tuple[int, int]]) -> Outcome[tuple[Framing, tuple[int, int]]]:
                bigger, covered = formed
                result = (bigger, bigger.size if isinstance(bigger.extent, RenderRegion) and not bigger.extent.crop else covered)
                return (
                    Ok(result)
                    if held.is_some() or not any(base.padding)
                    else render_cameras(scene)
                    .bind(
                        lambda cameras: self.recovery.recorded(
                            scene,
                            (
                                (scene.render, bigger.snapshot(scene.render.ppm_base)),
                                *((camera, snapshot) for camera in cameras for factor in base.growth(camera).to_list() for snapshot in widened(camera, float(factor)).to_list()),
                            ),
                            lambda ends: Grown(base=base, ends=ends),
                        )
                    )
                    .map(lambda _: result)
                )

            return base.rendered().bind(wrote)

        return self.recovery.stored.read(scene).bind(grow)

    # --- [REGIONS]

    def bordered(self, scene: bpy.types.Scene, region: Region) -> Outcome[Answer]:
        """Writes region with scene's existing crop preference."""
        extent = RenderRegion(region=region, crop=scene.render.use_crop_to_border)
        return answered(msgspec.structs.replace(self.read(scene), extent=extent).snapshot(scene.render.ppm_base).apply(scene.render), "Render region covers area", (("INFO", "Render region set"),))

    def selected(self, call: Call[Empty]) -> Outcome[Answer]:
        """Projects selected bounds into camera frame."""

        def projected(camera: bpy.types.Object, scene: bpy.types.Scene) -> Option[Region]:
            points = tuple(
                point.to_tuple()
                for item in call.context.selected_objects
                for corner in item.bound_box
                for point in (world_to_camera_view(scene, camera, item.matrix_world @ Vector(corner)),)
                if point.z > 0
            )
            return Some(Region.bounding(numpy.clip(numpy.asarray(points), 0.0, 1.0))) if points else NOTHING

        return rooted(bpy.types.Scene, call.context).bind(
            lambda scene: (
                option
                .of_optional(scene.camera)
                .bind(lambda camera: projected(camera, scene))
                .to_result_with(partial(Fault.of, HostReason.REQUIRED, "selection in front of scene camera"))
                .bind(lambda region: self.bordered(scene, region))
            )
        )

    def caption(self, context: bpy.types.Context) -> Option[str]:
        """Returns the pixels a render covers, overscan and border included, which the native size rows leave out."""
        return option.of_optional(context.scene).map(lambda scene: "{} x {} px rendered".format(*self.read(scene).pixels()))


# --- [COMPOSITION] ----------------------------------------------------------------------


@Operator.of(Empty, condition=Some(CAMERA_VIEW))
def camera_border(call: Call[Empty]) -> Outcome[Answer]:
    """Set render region to camera frame."""
    return joined(lambda scene, size: size.bordered(scene, Region()), rooted(bpy.types.Scene, call.context), FrameSize().bound(call.identity))


@Operator.of(Empty, condition=Some(CAMERA_VIEW & Count(collection=Descriptor(root=bpy.types.ViewLayer, owner=("objects",), prop=bpy.types.LayerObjects.bl_rna.properties["selected"]))))
def selection_border(call: Call[Empty]) -> Outcome[Answer]:
    """Set render region to selection bounds in camera view."""
    return FrameSize().bound(call.identity).bind(lambda framed: framed.selected(call))


class FrameSize(msgspec.Struct, frozen=True, kw_only=True):
    """Framing attachment, border commands, native-panel readings, and load restoration."""

    key: ClassVar[Key] = "framing"
    attachment: ClassVar[Attachment[Overscan]] = Attachment(key=key, form=Overscan, owner=bpy.types.Scene)
    prerequisites: ClassVar[tuple[Registrable, ...]] = (attachment,)

    def bound(self, identity: Identity) -> Outcome[Framed]:
        """Binds registered overscan and its recovery."""
        recovery = Recovery(stored=Stored.keyed(identity.manifest.id, f"{self.key}_recovery", msgspec.msgpack.Decoder(Grown)), before_after_of=lambda grown: grown.ends)
        return self.attachment.bound(identity).map(lambda attached: Framed(attached=attached, recovery=recovery))

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Returns declarations with callbacks binding after registration."""
        return (
            camera_border,
            selection_border,
            Append(target=RENDER_PT_format, rows=(Label(text=lambda context: identity.telemetry.settled(self.bound(identity)).bind(lambda framed: framed.caption(context)).to_list()),)),
            Append(
                target=RENDER_PT_frame_range,
                rows=(
                    Label(
                        text=lambda context: [
                            ", ".join(
                                f"{label} {bpy.utils.smpte_from_frame(end - start + 1)}, {end - start + 1} frames"
                                for label, start, end in (("Total", scene.frame_start, scene.frame_end), ("Preview", scene.frame_preview_start, scene.frame_preview_end))[: 1 + scene.use_preview_range]
                            )
                            for scene in option.of_optional(context.scene).to_list()
                        ]
                    ),
                ),
            ),
            UnitHandler(
                handlers=bpy.app.handlers.load_post,
                body=lambda: self.bound(identity).bind(lambda framed: accumulated(framed.recovery.reverted(scene) for scene in bpy.data.scenes).map(lambda _: None)),
            ),
        )


__all__ = ["FrameSize", "Framed", "Grown", "Overscan", "camera_border", "selection_border"]
