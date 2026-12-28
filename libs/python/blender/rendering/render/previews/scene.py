"""Small renders of a scene apart from it: a picture, a surface or an object, with effects over it, read back as pixels."""

from collections.abc import Callable
from contextlib import ExitStack
from functools import partial
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import ClassVar, Self

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from mathutils import Vector
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.addons.addon import Addon
from rasm.addons.registration.declarations import Declarations
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.evaluation.geometry import bound_corners
from rasm.datablocks.ids.ownership import OwnedIds, Ownership, Persistence
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import struct_at
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.nodes.expressions.values import Expr, mix, set_alpha
from rasm.nodes.groups.definitions import group_input, NodeGroup
from rasm.nodes.interfaces.panels import Interface
from rasm.nodes.interfaces.socket_types import DATA_TYPES
from rasm.nodes.trees.editing import tree_of
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.rasters.color.processors import space_processor, WorkingSpace
from rasm.rasters.color.viewing import DisplayView
from rasm.rasters.files.buffers import applied
from rasm.rasters.files.multilayer import Multilayer
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.transactions import remove_on_exit
from rasm.render.cameras.framing import framed
from rasm.render.compositor_effects import add_effect, COLOR_INPUT, COLOR_RESULT
from rasm.render.execution.engines import ENGINE_SAMPLES
from rasm.render.execution.render import private, RenderCall
from rasm.render.execution.renderers import NATIVE_RENDERER, Renderer
from rasm.render.files.nodes import FileItem, FileItems
from rasm.render.formats import OutputFormat
from rasm.render.previews.compositor import compose_preview, RoutedEntry, Staging
from rasm.render.previews.studio import CAMERA_OBJECT, CameraPose, CAMERAS, PreviewLighting, PreviewMesh, SUN_OBJECT, SURFACE_OBJECTS
from rasm.render.resolution.regions import RESOLUTION

# --- [TYPES] ----------------------------------------------------------------------------


class Readback(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Pixels of a preview with associated alpha, and the samples of its value where the surface covers them."""

    plane: NDArray[numpy.float32]
    colorspace: str
    values: Option[NDArray[numpy.float32]] = NOTHING

    @property
    def uniform(self) -> Option[float]:
        """Mean of the samples where their range is within a thousandth of their magnitude."""
        return self.values.filter(lambda held: held.size > 0 and float(numpy.ptp(held)) <= 1e-3 * max(1.0, float(numpy.abs(held).max()))).map(lambda held: float(held.mean()))

    def formed(self, view: DisplayView, config: PyOpenColorIO.Config) -> Outcome[Self]:
        """Applies a display view to the captured pixels."""
        return view.image(config, self.plane, self.colorspace).map(lambda image: msgspec.structs.replace(self, plane=image.pixels, colorspace=image.colorspace))


class PreviewScene(msgspec.Struct, frozen=True, kw_only=True):
    """Runtime scene every preview is rendered in, set up for each and put back after."""

    render: Renderer = NATIVE_RENDERER
    scene: ClassVar[Ownership[bpy.types.Scene]] = Ownership(kind=bpy.types.Scene, key="preview_scene", persistence=Persistence.RUNTIME)
    world: ClassVar[Ownership[bpy.types.World]] = Ownership(kind=bpy.types.World, key="preview_world", persistence=Persistence.RUNTIME)
    image: ClassVar[Ownership[bpy.types.Image]] = Ownership(kind=bpy.types.Image, key="preview_image", persistence=Persistence.RUNTIME)
    input_group: ClassVar[Ownership[bpy.types.NodeTree]] = Ownership(kind=bpy.types.CompositorNodeTree, key="preview_input", persistence=Persistence.RUNTIME)
    value: ClassVar[Identifier] = "value"

    # --- [RENDERS]

    def rendered(self, addon: Addon, staging: Staging) -> Outcome[Readback]:
        """Sets the scene up, renders it and reads what its compositor made."""
        source = staging.source
        with private(source), ExitStack() as release:

            def shown(item: bpy.types.Object, mesh: bpy.types.Mesh) -> Outcome[None]:
                release.callback(mesh.materials.clear)
                material = Ok(None) if staging.material is None else bpy_call(mesh, mesh.materials.append, staging.material)
                return combined(write(item, {"hide_render": False}, scope=release), material).map(lambda *_: None)

            def surfaced(scene: bpy.types.Scene, shape: PreviewMesh) -> Outcome[None]:
                return SURFACE_OBJECTS[shape].placed(addon, scene).bind(lambda pair: shown(*pair))

            def environment(scene: bpy.types.Scene) -> Outcome[None]:
                match staging.lighting.ambient:
                    case IdName() as named:
                        world = named.resolve(bpy.types.World).to_result_with(partial(Fault.of, Reason.ABSENT, bpy.data.worlds, member=named.name))
                    case _:
                        held = self.world.acquire(addon.manifest.id, lambda: bpy_call("Preview World", bpy.data.worlds.new, "Preview World"))
                        world = combined(held, staging.lighting.graph()).bind(
                            lambda block, graph: tree_of(block).bind(lambda tree: reconcile_tree(graph, tree, addon.manifest.id)).map(lambda _: block)
                        )
                return world.bind(lambda block: write(scene, {"world": block}, scope=release)).map(lambda _: None)

            def viewed(scene: bpy.types.Scene, camera: bpy.types.Object, data: bpy.types.Camera) -> Outcome[None]:
                match staging.viewpoint:
                    case CameraPose() as pose:
                        lens, transform = CAMERAS.get((pose, source.render.engine), CAMERAS[pose, None])
                        clips = {name: Descriptor.of(bpy.types.Camera, name, bpy.types.FloatProperty).prop.default for name in ("clip_start", "clip_end")}
                        aimed = combined(write(data, {**clips, **lens}), write(camera, transform)).map(lambda *_: None)
                        return aimed.bind(lambda _: surfaced(scene, staging.lighting.surface)) if pose is CameraPose.TOP and staging.pixels is None else aimed
                    case subject:
                        return linked(scene, subject).bind(lambda _: Ok(None) if isinstance(subject.data, bpy.types.Camera) else framing(scene, camera, data, subject))

            def linked(scene: bpy.types.Scene, subject: bpy.types.Object) -> Outcome[None]:
                objects = scene.collection.objects
                if subject in objects.values():
                    return Ok(None)
                return bpy_call(subject, objects.link, subject).map(lambda _: release.callback(objects.unlink, subject)).map(lambda _: None)

            def framing(scene: bpy.types.Scene, camera: bpy.types.Object, data: bpy.types.Camera, subject: bpy.types.Object) -> Outcome[None]:
                rotation = Vector((-0.55, 0.8, -0.5)).to_track_quat("-Z", "Y").to_euler()
                with bpy.context.temp_override(scene=scene):
                    return combined(write(data, {"type": "ORTHO"}), write(camera, {"rotation_euler": (rotation.x, rotation.y, rotation.z)})).bind(
                        lambda *_: framed(camera, bound_corners((subject,), graph := bpy.context.evaluated_depsgraph_get()).astype(numpy.float32), graph)
                    )

            def arranged(scene: bpy.types.Scene, optics: tuple[bpy.types.Object, bpy.types.Camera], light: tuple[bpy.types.Object, bpy.types.Light]) -> Outcome[Readback]:
                (camera, lens), viewpoint = optics, staging.viewpoint
                chosen = viewpoint if isinstance(viewpoint, bpy.types.Object) and isinstance(viewpoint.data, bpy.types.Camera) else camera
                return (
                    combined(viewed(scene, camera, lens), write(light[0], {"data.energy": staging.lighting.key, "rotation_euler": staging.lighting.aim}), environment(scene))
                    .bind(lambda *_: write(scene, {"camera": chosen}, scope=release))
                    .bind(lambda _: compose_preview(addon, staging, scene, release, image_owner=self.image, input_key=self.input_group.key))
                    .bind(lambda _: self._read(addon, scene, staging))
                )

            def prepared(scene: bpy.types.Scene) -> Outcome[Readback]:
                release.enter_context(private(scene))
                (width, height), aspect = staging.size, 1.0 if staging.rasters is None else float(staging.rasters[0].step[0] / staging.rasters[0].step[1])
                settings: dict[str, Value] = {
                    "render.resolution_percentage": 100,
                    "render.fps": source.render.fps,
                    "render.fps_base": source.render.fps_base,
                    "render.frame_map_old": source.render.frame_map_old,
                    "render.frame_map_new": source.render.frame_map_new,
                    "render.film_transparent": True,
                    "render.use_compositing": True,
                    "render.use_sequencer": False,
                    "render.use_multiview": False,
                    "render.use_motion_blur": False,
                    "render.use_border": False,
                    "render.use_stamp": False,
                    "render.resolution_x": max(width, RESOLUTION.hard_min),
                    "render.resolution_y": max(height, RESOLUTION.hard_min),
                    "render.pixel_aspect_x": max(1.0, aspect),
                    "render.pixel_aspect_y": max(1.0, 1.0 / aspect),
                }
                return (
                    combined(write(scene, settings), self.engine(source).bind(lambda snapshot: snapshot.apply(scene).outcome))
                    .map(lambda *_: (staging.time or SceneFrame.of(source)).apply(scene))
                    .bind(lambda _: combined(CAMERA_OBJECT.placed(addon, scene), SUN_OBJECT.placed(addon, scene)))
                    .bind(partial(arranged, scene))
                )

            return self.scene.acquire(addon.manifest.id, lambda: bpy_call("Preview", bpy.data.scenes.new, "Preview")).bind(prepared)

    def _read(self, addon: Addon, scene: bpy.types.Scene, staging: Staging, /) -> Outcome[Readback]:
        """Renders the scene once, its picture and the value and coverage of its surface each to a file, and reads them."""
        image, colorspace, value = group_input(COLOR_INPUT.key, bpy.types.NodeSocketColor), bpy.data.colorspace.working_space, addon.identifier(self.value)
        domain = Expr(kind=bpy.types.CompositorNodeBlankImage, inputs=(("Size", staging.size),), socket="Image", socket_type=bpy.types.NodeSocketColor, key=Some("domain"))
        fitted = set_alpha(mix(1.0, domain, image, socket_type=bpy.types.NodeSocketColor), image["Alpha"])
        try:
            with TemporaryDirectory(dir=bpy.app.tempdir) as directory, ExitStack() as release:
                aovs = scene.view_layers[0].aovs

                def measured(aov: bpy.types.AOV) -> dict[str, Expr]:
                    aov.name, aov.type = value, "VALUE"
                    return {key: Expr(kind=bpy.types.CompositorNodeRLayers, members={"scene": IdName.of(scene)}, socket=socket) for key, socket in (("value", value), ("coverage", "Alpha"))}

                def attached(passes: dict[str, Expr]) -> Outcome[bpy.types.SceneCompositorEffect]:
                    terms = {"image": fitted, **passes}
                    sink = Expr(
                        kind=bpy.types.CompositorNodeOutputFile,
                        inputs=tuple(terms.items()),
                        members=OutputFormat.lossless(colorspace).file_output(Path(directory)),
                        content=Some(FileItems(items={key: FileItem(name=key, socket_type=DATA_TYPES[term.socket_type]) for key, term in terms.items()})),
                    )
                    group = NodeGroup.of("preview_capture", Interface(inputs=(COLOR_INPUT,), outputs=(COLOR_RESULT,)), {COLOR_RESULT.key: image.keeping(sink)}, bpy.types.CompositorNodeTree)
                    tree = group.bind(lambda graph: msgspec.structs.replace(graph, saved=Persistence.RUNTIME, single=False).install(addon.manifest.id))
                    return remove_on_exit(release, bpy.data.node_groups.remove, tree).bind(partial(add_effect, scene, scope=release))

                def read(item: str, *channels: str) -> Outcome[NDArray[numpy.float32]]:
                    return Multilayer.read(Path(directory, f"{item}.exr")).bind(lambda file: file.picked(("",), channels))

                def readback(_: object) -> Outcome[Readback]:
                    samples = combined(read("value", "R"), read("coverage", "R")).map(_covered) if staging.value else Ok(NOTHING)
                    return combined(read("image", "R", "G", "B", "A"), samples).map(lambda plane, values: Readback(plane=plane, colorspace=colorspace, values=values))

                added = remove_on_exit(release, aovs.remove, bpy_call(scene, aovs.add)).map(measured) if staging.value else Ok(dict[str, Expr]())
                return added.bind(attached).bind(lambda _: self.render.render(scene, RenderCall(), namespace=addon.manifest.id)).bind(readback)
        except OSError as cause:
            return Error(Fault.of(Reason.FAILED, scene, cause))

    @staticmethod
    def engine(scene: bpy.types.Scene) -> Outcome[Snapshot]:
        """Captures the copied engine settings with preview samples replacing final samples."""
        samples = option.of_optional(ENGINE_SAMPLES.get(scene.render.engine))
        render = scene.render
        captured = accumulated(Descriptor.resolve(bpy.types.Scene, final.partition(".")[0], bpy.types.Property) for final, _preview in samples.to_list()).bind(
            lambda owners: Snapshot.capture(scene, owners) if owners else Ok(Snapshot.of(bpy.types.Scene, {}))
        )
        previewed = accumulated(
            Descriptor.resolve(bpy.types.Scene, preview, bpy.types.Property).bind(
                lambda held: struct_at(scene, held.owner).map(lambda owner: (final, held.read(owner))).to_result_with(lambda: Fault.of(Reason.ABSENT, scene, member=held.owner))
            )
            for final, preview in samples.to_list()
        )

        def effective(snapshot: Snapshot, overrides: tuple[tuple[str, Value], ...]) -> Snapshot:
            return Snapshot.of(
                bpy.types.Scene,
                {
                    "render.engine": render.engine,
                    "render.compositor_device": render.compositor_device,
                    "render.compositor_precision": render.compositor_precision,
                    "render.compositor_denoise_device": render.compositor_denoise_device,
                    "render.compositor_denoise_final_quality": render.compositor_denoise_preview_quality,
                    **snapshot.values,
                    **dict(overrides),
                },
            )

        return combined(captured, previewed).map(effective)

    def sampled(
        self,
        addon: Addon,
        scene: bpy.types.Scene,
        entries: tuple[bpy.types.SceneCompositorEffect, ...],
        pixels: NDArray[numpy.float32],
        *,
        viewpoint: CameraPose | bpy.types.Object = CameraPose.TOP,
        working: WorkingSpace | str | None = None,
        time: SceneFrame | None = None,
        place: Callable[[ExitStack, Addon, bpy.types.Scene, bpy.types.Scene], Outcome[None]] | None = None,
    ) -> Outcome[NDArray[numpy.float32]]:
        """Renders pixels through entries and those `place` adds, using a camera viewpoint or framing an object, with an optional working-space round trip."""
        channels, lighting = pixels.shape[2], PreviewLighting(ambient=None, key=0.0)
        routed = tuple(RoutedEntry(entry=entry, group=group) for entry in entries for group in option.of_optional(entry.node_group).to_list())

        def through(plane: NDArray[numpy.float32]) -> Outcome[NDArray[numpy.float32]]:
            staging = Staging(source=scene, input=plane, lighting=lighting, entries=routed, viewpoint=viewpoint, time=time, place=place)
            return self.rendered(addon, staging).map(lambda readback: readback.plane[..., :channels])

        if working is None:
            return through(pixels)
        config, host = PyOpenColorIO.GetCurrentConfig(), bpy.data.colorspace.working_space
        return combined(space_processor(config, working, host), space_processor(config, host, working)).bind(
            lambda forward, reverse: through(pixels if forward.isNoOp() else applied(forward, pixels)).map(lambda plane: plane if reverse.isNoOp() else applied(reverse, plane))
        )

    # --- [REGISTRATION]

    @property
    def ownerships(self) -> tuple[OwnedIds, ...]:
        """What a preview makes in the file."""
        return (
            self.scene,
            self.world,
            self.image,
            self.input_group,
            *(row for piece in SURFACE_OBJECTS.values() for row in (piece.objects, piece.data)),
            *(row for piece in (CAMERA_OBJECT, SUN_OBJECT) for row in (piece.objects, piece.data)),
        )

    def declarations(self, _addon: Addon) -> Declarations:
        """Registers the ownership of what a preview makes."""
        return self.ownerships


# --- [OPERATIONS] -----------------------------------------------------------------------


def _covered(samples: NDArray[numpy.float32], coverage: NDArray[numpy.float32], /) -> Option[NDArray[numpy.float32]]:
    alpha = coverage[..., 0]
    mask = alpha > 0.5
    return Some(samples[..., 0][mask] / alpha[mask])


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["PreviewScene"]
