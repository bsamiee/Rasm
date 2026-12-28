"""Scene overscan state, camera framing, and render border commands."""

from collections.abc import Iterable
from functools import partial
from itertools import chain, combinations
from typing import Annotated, ClassVar, Final

from bl_ui.properties_output import RENDER_PT_format, RENDER_PT_frame_range
import bpy
from bpy_extras.object_utils import world_to_camera_view
from expression import Error, NOTHING, Ok, Option, option, Some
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
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.conditions import Count, Equals
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import context_member
from rasm.datablocks.rna.writes import assigned
from rasm.datablocks.snapshots.recovery import Recovery
from rasm.datablocks.snapshots.restoration import BeforeAfter
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.editors.elements.menus import Append
from rasm.editors.layout.text import Label
from rasm.rasters.geometry.frames import Raster, Rectangle
from rasm.records.faults import accumulated, combined, Fault, Outcome
from rasm.records.fields import Identifier
from rasm.render_outputs.framing.regions import Extents, Framing, RenderRegion, Whole
from rasm.scene_editing.cameras.framing import widened
from rasm.scene_editing.cameras.views import render_cameras

# --- [VALUES] ---------------------------------------------------------------------------

CAMERA_VIEW: Final = Equals(descriptor=Descriptor(root=bpy.types.RegionView3D, prop=bpy.types.RegionView3D.bl_rna.properties["view_perspective"]), accepted=("CAMERA",))

# --- [TYPES] ----------------------------------------------------------------------------


class Grown(msgspec.Struct, frozen=True, kw_only=True):
    """Original framing and native values around overscan writes."""

    base: Framing
    ends: BeforeAfter


class Overscan(bpy.types.PropertyGroup):
    """Overscan a whole-frame render grows by."""

    overscan: Annotated[float, bpy.props.FloatProperty(name="Overscan", description="Share of frame side added past each edge, camera widened to keep view", min=0.0, soft_max=0.25, precision=3)]


class Framed(msgspec.Struct, frozen=True, kw_only=True):
    """Overscan attachment and stored pre-render state."""

    attached: Attached[Overscan]
    recovery: Recovery[Grown]

    # --- [ACCESS]

    def read(self, scene: bpy.types.Scene, extent: Option[Extents] = NOTHING) -> Framing:
        """Reads native framing and attached overscan, `extent` in place of the native one when given."""
        return extent.map(lambda held: msgspec.structs.replace(Framing.of(scene.render), extent=held)).default_with(lambda: Framing.of(scene.render, self.attached.struct(scene).overscan))

    def written(self, scene: bpy.types.Scene, framing: Framing) -> Outcome[None]:
        """Writes native and attached framing, keeping density unit."""
        return combined(
            framing.snapshot(scene.render.ppm_base).apply(scene.render).outcome,
            assigned(self.attached.struct(scene), {("overscan",): framing.extent.overscan}) if isinstance(framing.extent, Whole) else Ok(None),
        ).map(lambda *_: None)

    # --- [RENDERING]

    def base(self, scene: bpy.types.Scene) -> Outcome[Option[Framing]]:
        """Returns original camera framing, Nothing outside a grown render."""
        return self.recovery.stored.read(scene).map(lambda held: held.map(lambda grown: grown.base))

    def rasters(self, scene: bpy.types.Scene) -> Outcome[tuple[Raster, Raster]]:
        """Reads native initial render pixels in the original camera domain retained during overscan."""
        current = Framing.of(scene.render)
        return self.recovery.stored.read(scene).bind(lambda held: current.rendered().map(lambda _: current.rasters(held.map(lambda grown: grown.base).default_value(current))))

    def grown(self, scene: bpy.types.Scene) -> Outcome[tuple[Framing, tuple[int, int]]]:
        """Grows overscan, recording render and camera writes."""

        def grow(recovery: Option[Grown]) -> Outcome[tuple[Framing, tuple[int, int]]]:
            base = self.read(scene, recovery.map(lambda _: Whole()))

            def write(formed: tuple[Framing, tuple[int, int]]) -> Outcome[tuple[Framing, tuple[int, int]]]:
                frame, window = formed
                output = (frame, frame.size if isinstance(frame.extent, RenderRegion) and not frame.extent.crop else window)
                if not any(base.padding):
                    return Ok(output)
                return (
                    render_cameras(scene)
                    .bind(
                        lambda cameras: self.recovery.recorded(
                            scene,
                            (
                                (scene.render, frame.snapshot(scene.render.ppm_base)),
                                *((camera, patch) for camera in cameras for factor in base.growth(camera).to_list() for patch in widened(camera, float(factor)).to_list()),
                            ),
                            lambda ends: Grown(base=base, ends=ends),
                        )
                    )
                    .map(lambda _: output)
                )

            return base.rendered().bind(write)

        return self.recovery.stored.read(scene).bind(grow)

    # --- [REGIONS]

    def bordered(self, scene: bpy.types.Scene, region: Rectangle) -> Outcome[Answer]:
        """Writes region with scene's existing crop preference."""
        extent = RenderRegion(region=region, crop=scene.render.use_crop_to_border)
        return answered(msgspec.structs.replace(self.read(scene), extent=extent).snapshot(scene.render.ppm_base).apply(scene.render), "Render region covers area", (("INFO", "Render region set"),))

    def selected(self, call: Call[Empty]) -> Outcome[Answer]:
        """Projects selected bounds into camera frame."""
        return context_member(call.context, bpy.types.Scene).bind(lambda scene: projected_region(scene, call.context.selected_objects).bind(lambda region: self.bordered(scene, region)))

    def caption(self, context: bpy.types.Context) -> Option[str]:
        """Returns the pixels a render covers, overscan and border included, which the native size rows leave out."""
        return option.of_optional(context.scene).map(lambda scene: "{} x {} px rendered".format(*self.read(scene).pixels()))


class FrameSize(msgspec.Struct, frozen=True, kw_only=True):
    """Framing attachment, border commands, native-panel readings, and load restoration."""

    key: ClassVar[Identifier] = "framing"
    attachment: ClassVar[Attachment[Overscan]] = Attachment(key=key, form=Overscan, owner=bpy.types.Scene)
    prerequisites: ClassVar[tuple[Registrable, ...]] = (attachment,)

    def bound(self, identity: Identity) -> Outcome[Framed]:
        """Binds registered overscan and its recovery."""
        recovery = Recovery(stored=RecordProperty.of(identity.manifest.id, f"{self.key}_recovery", msgspec.msgpack.Decoder(Grown)), before_after_of=lambda grown: grown.ends)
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


# --- [OPERATIONS] -----------------------------------------------------------------------


def projected_region(scene: bpy.types.Scene, objects: Iterable[bpy.types.Object]) -> Outcome[Rectangle]:
    """Project object bounds clipped to the scene camera's depth interval and frame."""
    camera = scene.camera
    if camera is None or not isinstance(optics := camera.data, bpy.types.Camera):
        return Error(Fault.of(BlenderReason.REQUIRED, scene, member="camera"))
    view = camera.matrix_world.normalized().inverted_safe()
    near, far = optics.clip_start, optics.clip_end

    def clipped_bounds(item: bpy.types.Object) -> Iterable[Vector]:
        world = item.matrix_world
        corners = tuple(world @ Vector(corner) for corner in item.bound_box)
        samples = tuple((-(view @ corner).z, corner) for corner in corners)
        return (
            *(point for depth, point in samples if near <= depth <= far),
            *(
                a.lerp(b, (plane - low) / (high - low))
                for first, second in combinations(samples, 2)
                for (low, a), (high, b) in (sorted((first, second), key=lambda row: row[0]),)
                for plane in (near, far)
                if low < plane < high
            ),
        )

    points = tuple(world_to_camera_view(scene, camera, point).to_tuple() for point in chain.from_iterable(map(clipped_bounds, objects)))
    region = Some(Rectangle.bounding(numpy.clip(numpy.asarray(points), 0.0, 1.0))) if points else NOTHING
    return region.filter(lambda rect: rect.left < rect.right and rect.bottom < rect.top).to_result_with(partial(Fault.of, BlenderReason.REQUIRED, scene, member="selection in the camera frame"))


@Operator.of(Empty, condition=Some(CAMERA_VIEW))
def camera_border(call: Call[Empty]) -> Outcome[Answer]:
    """Set render region to camera frame."""
    return combined(context_member(call.context, bpy.types.Scene), FrameSize().bound(call.identity)).bind(lambda scene, size: size.bordered(scene, Rectangle()))


@Operator.of(Empty, condition=Some(CAMERA_VIEW & Count(collection=Descriptor(root=bpy.types.ViewLayer, owner=("objects",), prop=bpy.types.LayerObjects.bl_rna.properties["selected"]))))
def selection_border(call: Call[Empty]) -> Outcome[Answer]:
    """Set render region to selection bounds in camera view."""
    return FrameSize().bound(call.identity).bind(lambda framed: framed.selected(call))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FrameSize", "Framed", "Grown", "Overscan", "camera_border", "projected_region", "selection_border"]
