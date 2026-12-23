"""Acquires, renders, and reads back Blender preview scenes."""

from collections.abc import Callable, Generator
from contextlib import contextmanager, ExitStack
from functools import partial
from typing import ClassVar

import bpy
from expression import NOTHING, Ok, option, Some
from expression.extra.result import catch
from mathutils import Vector
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.lifecycle.identity import Identity
from rasm.addons.registration.declarations import Acquisitions
from rasm.datablocks.errors import HostReason
from rasm.datablocks.evaluation.depsgraph import SceneSample
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.ids.ownership import MarkedIDs, Ownership, Saved
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.edits import assigned
from rasm.datablocks.rna.paths import rna, RnaPath, struct_at
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import written
from rasm.datablocks.snapshots.records import Snapshot
from rasm.nodes.trees.editing import tree_of
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.rasters.color.processors import space_processor, WorkingSpace
from rasm.rasters.files.buffers import applied
from rasm.records.faults import accumulated, combined, Fault, joined, Outcome, paired, Reason
from rasm.render_outputs.framing.regions import RESOLUTION
from rasm.render_sessions.capture.results import intermediate, RENDER_ORIGINS
from rasm.render_sessions.execution.render import native, Render, RenderCall
from rasm.render_sessions.execution.sample_counts import ENGINE_SAMPLES
from rasm.render_sessions.previews.capture import capture, Readback
from rasm.render_sessions.previews.compositor import compose_preview, RoutedEntry, Staging
from rasm.render_sessions.previews.lighting import PreviewLighting, White
from rasm.render_sessions.previews.rig import CAMERA_OBJECT, CameraPose, CAMERAS, PreviewMesh, SUN_OBJECT, SURFACE_OBJECTS
from rasm.render_sessions.staging.render import StagedRender
from rasm.scene_editing.cameras.framing import framed
from rasm.scene_editing.objects.geometry import bound_corners

# --- [TYPES] ----------------------------------------------------------------------------


class PreviewScene(msgspec.Struct, frozen=True, kw_only=True):
    """Owned preview scene and final compositor readback."""

    render: Render | StagedRender = native
    scene: ClassVar[Ownership[bpy.types.Scene]] = Ownership(kind=bpy.types.Scene, key="preview_scene", saved=Saved.NEVER)
    world: ClassVar[Ownership[bpy.types.World]] = Ownership(kind=bpy.types.World, key="preview_world", saved=Saved.NEVER)
    image: ClassVar[Ownership[bpy.types.Image]] = Ownership(kind=bpy.types.Image, key="preview_image", saved=Saved.NEVER)
    input_group: ClassVar[Ownership[bpy.types.NodeTree]] = Ownership(kind=bpy.types.CompositorNodeTree, key="preview_input", saved=Saved.NEVER)
    value: ClassVar[Key] = "value"

    # --- [STAGES]

    @staticmethod
    def engine(scene: bpy.types.Scene) -> Outcome[Snapshot]:
        """Captures the copied engine settings with preview samples replacing final samples."""
        samples = option.of_optional(ENGINE_SAMPLES.get(scene.render.engine))
        render = scene.render
        captured = accumulated(Descriptor.resolve(bpy.types.Scene, final[:1], bpy.types.Property) for final, _preview in samples.to_list()).bind(
            lambda owners: Snapshot.capture(scene, Some(owners)) if owners else Ok(Snapshot.of(bpy.types.Scene, {}))
        )
        previewed = accumulated(
            Descriptor.resolve(bpy.types.Scene, preview, bpy.types.Property).bind(
                lambda held: struct_at(scene, held.owner).map(lambda owner: (final, held.read(owner))).to_result_with(lambda: Fault.of(Reason.ABSENT, scene, member=rna(held.owner)))
            )
            for final, preview in samples.to_list()
        )

        def effective(snapshot: Snapshot, overrides: tuple[tuple[RnaPath, Value], ...]) -> Snapshot:
            return Snapshot.of(
                bpy.types.Scene,
                {
                    ("render", "engine"): render.engine,
                    ("render", "compositor_device"): render.compositor_device,
                    ("render", "compositor_precision"): render.compositor_precision,
                    ("render", "compositor_denoise_device"): render.compositor_denoise_device,
                    ("render", "compositor_denoise_final_quality"): render.compositor_denoise_preview_quality,
                    **{(*path, *name): value for path, owner in snapshot.tree.rows for name, value in owner.rows},
                    **dict(overrides),
                },
            )

        return combined(effective, captured, previewed)

    @contextmanager
    def staged(self, identity: Identity, staging: Staging) -> Generator[Outcome[bpy.types.Scene]]:
        """Stages a final render at the preview's own raster size."""
        release = ExitStack()

        def undone(request: object, step: Callable[[], object]) -> None:
            def restored() -> None:
                identity.telemetry.faulted(catch(step, exception=RuntimeError)().map_error(partial(Fault.of, HostReason.REFUSED, request)))

            release.callback(restored)

        def lit(light: bpy.types.Object, data: bpy.types.Light) -> Outcome[None]:
            match staging.sun:
                case bpy.types.Light() as held:
                    undone(light, partial(setattr, light, "data", data))
                    return written(light, ("data",), held).map(lambda _: None)
                case members:
                    return assigned(light, members)

        def surfaced(scene: bpy.types.Scene, shape: PreviewMesh) -> Outcome[None]:
            def shown(pair: tuple[bpy.types.Object, bpy.types.Mesh]) -> Outcome[None]:
                item, mesh = pair
                undone(item, partial(setattr, item, "hide_render", item.hide_render))
                undone(mesh, mesh.materials.clear)
                return (
                    written(item, ("hide_render",), value=False)
                    .bind(
                        lambda _: accumulated(
                            catch(mesh.materials.append, exception=RuntimeError)(material).map_error(partial(Fault.of, HostReason.REFUSED, mesh)) for material in staging.material.to_list()
                        )
                    )
                    .map(lambda _: None)
                )

            return SURFACE_OBJECTS[shape].placed(identity, scene).bind(shown)

        def aimed(scene: bpy.types.Scene, camera: bpy.types.Object, data: bpy.types.Camera) -> Outcome[None]:
            match staging.viewpoint:
                case CameraPose() as pose:
                    lens, transform = CAMERAS.get((pose, staging.source.render.engine), CAMERAS[pose, None])
                    clips = {(name,): Descriptor.of(bpy.types.Camera, (name,), bpy.types.FloatProperty).prop.default for name in ("clip_start", "clip_end")}
                    return paired(assigned(data, {**clips, **lens}), assigned(camera, transform)).map(lambda _: None)
                case bpy.types.Object(data=bpy.types.Camera()):
                    return Ok(None)
                case bpy.types.Object() as subject:
                    rotation = Vector((-0.55, 0.8, -0.5)).to_track_quat("-Z", "Y").to_euler()
                    with bpy.context.temp_override(scene=scene):
                        return paired(assigned(data, {("type",): "ORTHO"}), assigned(camera, {("rotation_euler",): (rotation.x, rotation.y, rotation.z)})).bind(
                            lambda _: framed(camera, bound_corners((subject,), graph := bpy.context.evaluated_depsgraph_get()).astype(numpy.float32), graph)
                        )

        def environment(scene: bpy.types.Scene) -> Outcome[None]:
            undone(scene, partial(setattr, scene, "world", scene.world))
            match staging.world:
                case bpy.types.World() as held:
                    world = Ok(held)
                case graph:
                    world = self.world.created(identity.manifest.id, bpy.data.worlds.new, "Preview World").bind(
                        lambda held: tree_of(held).bind(lambda tree: reconcile_tree(graph, tree, identity.manifest.id)).map(lambda _: held)
                    )
            return world.bind(lambda held: written(scene, ("world",), held)).map(lambda _: None)

        def arranged(scene: bpy.types.Scene, optics: tuple[bpy.types.Object, bpy.types.Camera], light: tuple[bpy.types.Object, bpy.types.Light]) -> Outcome[bpy.types.Scene]:
            camera, lens = optics
            viewpoint = staging.viewpoint
            selected = viewpoint if isinstance(viewpoint, bpy.types.Object) and isinstance(viewpoint.data, bpy.types.Camera) else camera
            undone(scene, partial(setattr, scene, "camera", scene.camera))
            objects = scene.collection.objects
            linked = (
                catch(objects.link, exception=RuntimeError)(viewpoint).map_error(partial(Fault.of, HostReason.REFUSED, viewpoint)).map(lambda _: undone(viewpoint, partial(objects.unlink, viewpoint)))
                if isinstance(viewpoint, bpy.types.Object) and viewpoint not in objects.values()
                else Ok(None)
            )

            return (
                paired(linked, staging.surface.map(lambda shape: surfaced(scene, shape)).default_value(Ok(None)))
                .bind(lambda _: written(scene, ("camera",), selected))
                .bind(lambda _: paired(lit(*light), aimed(scene, camera, lens), environment(scene)))
                .bind(lambda _: compose_preview(identity, staging, scene, release, image_owner=self.image, input_key=self.input_group.key))
                .map(lambda _: scene)
            )

        def prepared(scene: bpy.types.Scene) -> Outcome[bpy.types.Scene]:
            release.enter_context(intermediate(identity, scene))
            source = staging.source
            width, height = staging.size
            aspect = staging.rasters.map(lambda pair: float(pair[0].step[0] / pair[0].step[1])).default_value(1.0)
            settings: dict[RnaPath, Value] = {
                ("render", "resolution_percentage"): 100,
                ("render", "fps"): source.render.fps,
                ("render", "fps_base"): source.render.fps_base,
                ("render", "frame_map_old"): source.render.frame_map_old,
                ("render", "frame_map_new"): source.render.frame_map_new,
                ("render", "film_transparent"): staging.transparent,
                ("render", "use_compositing"): True,
                ("render", "use_sequencer"): False,
                ("render", "use_multiview"): False,
                ("render", "use_motion_blur"): False,
                ("render", "use_border"): False,
                ("render", "use_stamp"): False,
                ("render", "resolution_x"): max(width, RESOLUTION.hard_min),
                ("render", "resolution_y"): max(height, RESOLUTION.hard_min),
                ("render", "pixel_aspect_x"): max(1.0, aspect),
                ("render", "pixel_aspect_y"): max(1.0, 1.0 / aspect),
            }
            return (
                paired(assigned(scene, settings), self.engine(source).bind(lambda snapshot: snapshot.apply(scene).outcome))
                .map(lambda _: (staging.time or SceneSample.of(source)).apply(scene))
                .bind(lambda _: joined(partial(arranged, scene), CAMERA_OBJECT.placed(identity, scene), SUN_OBJECT.placed(identity, scene)))
            )

        with release:
            yield self.scene.created(identity.manifest.id, bpy.data.scenes.new, "Preview").bind(prepared)

    # --- [READBACK]

    def rendered(self, identity: Identity, staging: Staging) -> Outcome[Readback]:
        """Stages the scene, renders it, and reads its compositor output."""

        def render(scene: bpy.types.Scene) -> Outcome[object]:
            return self.render.rendered(identity, scene, RenderCall(), rasters=staging.rasters) if isinstance(self.render, StagedRender) else self.render(identity, scene, RenderCall())

        value = Some(identity.identifier(self.value)) if staging.value else NOTHING
        with intermediate(identity, staging.source), self.staged(identity, staging) as staged:
            return staged.bind(lambda scene: capture(identity, render, scene, size=staging.size, value=value))

    def sampled(
        self,
        identity: Identity,
        scene: bpy.types.Scene,
        entries: tuple[bpy.types.SceneCompositorEffect, ...],
        pixels: NDArray[numpy.float32],
        *,
        viewpoint: CameraPose | bpy.types.Object | None = None,
        working: WorkingSpace | str | None = None,
        time: SceneSample | None = None,
    ) -> Outcome[NDArray[numpy.float32]]:
        """Renders pixels through entries, using a camera viewpoint or framing an object, with an optional working-space round trip."""
        channels = pixels.shape[2]
        lighting = PreviewLighting(ambient=White(), key=0.0)
        routed = tuple(RoutedEntry(entry=entry, group=group) for entry in entries for group in option.of_optional(entry.node_group).to_list())
        point = CameraPose.TOP if viewpoint is None else viewpoint

        def sampled(plane: NDArray[numpy.float32]) -> Outcome[NDArray[numpy.float32]]:
            return (
                lighting
                .prepared()
                .bind(lambda prepared: self.rendered(identity, Staging(source=scene, input=plane, world=prepared[0], sun=lighting.sun, entries=routed, viewpoint=point, time=time)))
                .map(lambda readback: readback.plane[..., :channels])
            )

        match working:
            case None:
                return sampled(pixels)
            case _:
                config, host = PyOpenColorIO.GetCurrentConfig(), bpy.data.colorspace.working_space
                return joined(
                    lambda forward, reverse: sampled(pixels if forward.isNoOp() else applied(forward, pixels)).map(lambda plane: plane if reverse.isNoOp() else applied(reverse, plane)),
                    space_processor(config, working, host),
                    space_processor(config, host, working),
                )

    # --- [REGISTRATION]

    @property
    def ownerships(self) -> tuple[MarkedIDs, ...]:
        """Declarations for blocks created by staging and capture."""
        return (
            self.scene,
            self.world,
            self.image,
            self.input_group,
            *(row for piece in SURFACE_OBJECTS.values() for row in (piece.objects, piece.data)),
            CAMERA_OBJECT.objects,
            CAMERA_OBJECT.data,
            SUN_OBJECT.objects,
            SUN_OBJECT.data,
        )

    def runtime_blocks(self, identity: Identity, /) -> tuple[bpy.types.ID, ...]:
        """Returns the service's runtime data held by this registration."""
        return tuple(block for owner in self.ownerships for block, _ in owner.held(identity.manifest.id) if block.is_runtime_data)

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Registers staging and capture ownership with render tracking."""
        renderer = self.render if isinstance(self.render, StagedRender) else RENDER_ORIGINS
        return (renderer, *self.ownerships)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PreviewScene"]
