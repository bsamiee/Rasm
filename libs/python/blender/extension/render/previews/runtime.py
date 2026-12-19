"""Stage preview scenes and sample compositor effects against an image plane."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager, ExitStack
from dataclasses import dataclass, field
from enum import auto, Enum
from functools import cache, partial
import math
from types import MappingProxyType
from typing import ClassVar, Final, Protocol, Self

import bmesh
import bpy
from expression import NOTHING, Ok, Option, option, Some, try_downcast
from expression.collections import seq
from expression.extra.result import catch
from mathutils import Vector
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.imaging.color.processors import DisplayView, space_processor, WorkingSpace
from rasm.imaging.files.buffers import applied
from rasm.imaging.geometry.frames import Raster, Region
from rasm.records.faults import accumulated, combined, Fault, joined, Outcome, paired, Reason
from rasm.records.fields import Case, label, NonNegative
from rasm.records.stores import ContentHash

from ...data.ids.images import filled, loaded, Tag
from ...data.ids.ownership import Mark, Ownership, Saved, tracked
from ...data.ids.references import Handle, IdName
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions, Registrable
from ...data.rna.descriptors import Descriptor, Value, written
from ...data.rna.paths import rna, RnaPath, rooted, struct_at
from ...data.rna.snapshots import assigned, Snapshot
from ...errors import HostReason
from ...nodes.graph import Graph
from ...nodes.groups import built
from ...nodes.interface import Interface, Socket
from ...nodes.reconcile import made, reconciled
from ...nodes.terms import Expr, Term
from ...nodes.trees import group_set, nested, tree_of
from ...scene.cameras import framed
from ...scene.objects import bound_corners, owned_object
from ...scene.worlds import shaders
from ..compositor.entries import added_entry, Enabled
from ..compositor.inputs import inputs_of, restored
from ..outputs.frames import SceneSample
from ..outputs.framing import RESOLUTION
from ..outputs.results import intermediate, INTERMEDIATES, RENDER_ORIGINS
from ..sessions.execution import ENGINE_SAMPLES, native, reads_render, Render, RenderCall
from ..sessions.staging import StagedRender
from .capture import CAPTURE, capture, Readback
from .fingerprints import fingerprinted

# --- [TYPES] ----------------------------------------------------------------------------


class PreviewMesh(Enum):
    """Shader preview surface, named after the material preview type the host offers."""

    SPHERE = auto()
    CUBE = auto()
    FLAT = auto()

    def filled(self, mesh: bpy.types.Mesh) -> Outcome[bpy.types.Mesh]:
        """Fills a mesh with the surface's UV-mapped geometry and shading."""
        with ExitStack() as release:
            surface = bmesh.new()
            release.callback(surface.free)
            surface.loops.layers.uv.new("UVMap")
            match self:
                case PreviewMesh.FLAT:
                    bmesh.ops.create_grid(surface, x_segments=1, y_segments=1, size=1.0, calc_uvs=True)
                case PreviewMesh.SPHERE:
                    bmesh.ops.create_uvsphere(surface, u_segments=48, v_segments=24, radius=0.92, calc_uvs=True)
                case PreviewMesh.CUBE:
                    bmesh.ops.create_cube(surface, size=1.0, calc_uvs=True)
            surface.to_mesh(mesh)
        (mesh.shade_smooth if self is PreviewMesh.SPHERE else mesh.shade_flat)()
        return Ok(mesh)

    @property
    def rest(self) -> Mapping[RnaPath, Value]:
        """Members of the surface's object between renders: hidden at the origin, turned and scaled to fill the frame."""
        match self:
            case PreviewMesh.SPHERE:
                rotation, scale = (0.0, 0.0, 0.0), (1.0, 1.0, 1.0)
            case PreviewMesh.CUBE:
                rotation, scale = (math.pi / 4.0, math.atan(math.sqrt(0.5)), 0.0), (0.98, 0.98, 0.98)
            case PreviewMesh.FLAT:
                rotation, scale = (0.0, 0.0, 0.0), (1.04, 1.04, 1.0)
        return {("location",): (0.0, 0.0, 0.0), ("rotation_euler",): rotation, ("scale",): scale, ("hide_render",): True}


class CameraPose(Enum):
    """Fixed preview camera: orthographic above the surface, panoramic at the world origin, or perspective from the front into a world volume."""

    TOP = auto()
    PANORAMA = auto()
    FRONT = auto()


type Ambient = White | Studio


class BlockOwnership(Registrable, Protocol):
    """Registered owner of native datablocks."""

    def held(self, identity: Identity, /) -> tuple[tuple[bpy.types.ID, Mark], ...]:
        """Returns the owner's blocks and marks."""


# --- [CONSTANTS] ------------------------------------------------------------------------


CAMERAS: Final[Mapping[tuple[CameraPose, str | None], tuple[Mapping[RnaPath, Value], Mapping[RnaPath, Value]]]] = MappingProxyType({
    (CameraPose.TOP, None): ({("type",): "ORTHO", ("ortho_scale",): 2.0}, {("location",): (0.0, 0.0, 2.0), ("rotation_euler",): (0.0, 0.0, 0.0)}),
    (CameraPose.PANORAMA, "CYCLES"): ({("type",): "PANO", ("panorama_type",): "EQUIRECTANGULAR"}, {("location",): (0.0, 0.0, 0.0), ("rotation_euler",): (math.pi / 2.0, 0.0, 0.0)}),
    (CameraPose.PANORAMA, None): ({("type",): "PERSP", ("lens",): 12.0}, {("location",): (0.0, 0.0, 0.0), ("rotation_euler",): (1.3, 0.0, 0.0)}),
    (CameraPose.FRONT, None): ({("type",): "PERSP", ("lens",): 45.0}, {("location",): (0.0, -4.0, 0.0), ("rotation_euler",): (math.pi / 2.0, 0.0, 0.0)}),
})
FIXED_TRANSFORM: Final[Mapping[RnaPath, Value]] = MappingProxyType({("location",): (0.0, 0.0, 0.0), ("rotation_euler",): (0.0, 0.0, 0.0), ("scale",): (1.0, 1.0, 1.0), ("hide_render",): False})

# --- [MODELS] ---------------------------------------------------------------------------


class White(Case, frozen=True):
    """Uniform white ambient light."""


class Studio(Case, frozen=True, kw_only=True):
    """Blender studio light environment."""

    name: str = "forest.exr"


class PreviewLighting(msgspec.Struct, frozen=True, kw_only=True):
    """Preview surface, ambient, its strength, and the key sun's strength and rotation."""

    surface: PreviewMesh = PreviewMesh.SPHERE
    ambient: Ambient = Studio()
    strength: NonNegative = 1.0
    key: NonNegative = 2.0
    aim: tuple[float, float, float] = (0.9, 0.15, 0.5)

    def prepared(self) -> Outcome[tuple[Graph, tuple[bpy.types.Image, ...]]]:
        """Builds the world graph over its actual studio image or flat white backdrop."""

        def graphed(color: Term, images: tuple[bpy.types.Image, ...]) -> Outcome[tuple[Graph, tuple[bpy.types.Image, ...]]]:
            return shaders(Expr(kind=bpy.types.ShaderNodeBackground, inputs=(("Color", color), ("Strength", self.strength)), socket="Background")).map(lambda graph: (graph, images))

        match self.ambient:
            case White():
                return graphed((1.0, 1.0, 1.0, 1.0), ())
            case Studio(name=name):
                return (
                    rooted(bpy.types.Preferences, bpy.context)
                    .bind(
                        lambda preferences: (
                            catch(lambda: preferences.studio_lights[name], exception=KeyError)()
                            .map_error(partial(Fault.of, Reason.ABSENT, preferences.studio_lights, member=name))
                            .filter_with(lambda light: light.type == "WORLD", lambda _: Fault.of(Reason.ABSENT, preferences.studio_lights, member=name))
                            .map(lambda light: light.path)
                        )
                    )
                    .bind(lambda path: loaded(path, Tag()))
                    .bind(lambda image: graphed(Expr(kind=bpy.types.ShaderNodeTexEnvironment, members={"image": IdName.of(image)}, socket="Color", socket_type=bpy.types.NodeSocketColor), (image,)))
                )

    @property
    def sun(self) -> Mapping[RnaPath, Value]:
        """Key sun at key strength and aim as light object members."""
        return {("data", "energy"): self.key, ("rotation_euler",): self.aim}


class PreviewObject[D: bpy.types.Mesh | bpy.types.Camera | bpy.types.Light](msgspec.Struct, frozen=True, kw_only=True):
    """Owned preview object over owned data every preview render reuses."""

    data: Ownership[D]
    created: Callable[[bpy.types.BlendData, str], D]
    rest: Mapping[RnaPath, Value]
    seeded: Callable[[D], Outcome[D]] = Ok

    @property
    def objects(self) -> Ownership[bpy.types.Object]:
        """Ownership of the object, keyed as its data."""
        return Ownership(kind=bpy.types.Object, key=self.data.key, saved=Saved.NEVER)

    def placed(self, identity: Identity, scene: bpy.types.Scene) -> Outcome[tuple[bpy.types.Object, D]]:
        """Returns the owned object and data, the object linked into the scene once and placed at rest."""
        name = label(self.data.key)
        return owned_object((self.objects, self.data), name, partial(self.created, bpy.data, name), scene.collection, identity, seeded=self.seeded).bind(
            lambda pair: assigned(pair[0], self.rest).map(lambda _: pair)
        )


class RoutedEntry(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Source effect entry with own or routed group."""

    entry: bpy.types.SceneCompositorEffect
    group: bpy.types.NodeTree
    values: Snapshot | None = None

    @classmethod
    def of(cls, source: bpy.types.Scene, enabled: Enabled) -> tuple[Self, ...]:
        """Returns enabled source entries with groups reading no scene render."""
        return tuple(
            cls(entry=entry, group=group)
            for entry in source.compositor_effects
            for group in option.of_optional(entry.node_group).to_list()
            if enabled.descriptor.read(entry) is True and not any(reads_render(node) for tree in nested((group,)) for node in tree.nodes)
        )


class Staging(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Preview scene state of one render."""

    source: bpy.types.Scene
    input: tuple[int, int] | NDArray[numpy.float32]
    world: Graph | bpy.types.World
    sun: Mapping[RnaPath, Value] | bpy.types.Light
    entries: tuple[RoutedEntry, ...] = ()
    place: Callable[[ExitStack, Identity, bpy.types.Scene, bpy.types.Scene, Option[tuple[Raster, Raster]]], Outcome[None]] | None = None
    transparent: bool = True
    surface: Option[PreviewMesh] = NOTHING
    material: Option[bpy.types.Material] = NOTHING
    viewpoint: CameraPose | bpy.types.Object = CameraPose.TOP
    value: bool = False
    rasters: Option[tuple[Raster, Raster]] = NOTHING
    time: SceneSample | None = None

    @property
    def size(self) -> tuple[int, int]:
        """Width and height of the actual input plane or rendered surface."""
        return (source.shape[1], source.shape[0]) if isinstance(source := self.input, numpy.ndarray) else source


# --- [SERVICES] -------------------------------------------------------------------------


class PreviewScene(msgspec.Struct, frozen=True, kw_only=True):
    """Owned preview scene and final compositor readback."""

    # --- [STATE]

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

    def input_built(self, identity: Identity, pixels: NDArray[numpy.float32]) -> Outcome[bpy.types.NodeTree]:
        """Returns the group reading pixels through a runtime image."""
        height, width, _ = pixels.shape
        tag = Tag(space=Some(bpy.data.colorspace.working_space), alpha=Some("PREMUL"))

        def new_image() -> Outcome[bpy.types.Image]:
            return catch(bpy.data.images.new, exception=RuntimeError)("Preview Input", width=width, height=height, alpha=True, float_buffer=True).map_error(
                partial(Fault.of, HostReason.REFUSED, self.image.key)
            )

        def graphed(image: bpy.types.Image) -> Outcome[bpy.types.NodeTree]:
            source = Expr(kind=bpy.types.CompositorNodeImage, members={"image": IdName.of(image)}, socket="Image", socket_type=bpy.types.NodeSocketColor)
            face = Interface(outputs=(Socket(key="image", name="Image", kind=bpy.types.NodeSocketColor),))
            return (
                (Ok(None) if tuple(image.size) == (width, height) else catch(image.scale, exception=RuntimeError)(width, height).map_error(partial(Fault.of, HostReason.REFUSED, self.image.key)))
                .bind(lambda _: filled(image, pixels))
                .bind(lambda _: built(self.input_group.key, face, {"image": source}, bpy.types.CompositorNodeTree, name=Some("Preview Input")))
                .bind(lambda group: made(msgspec.structs.replace(group, saved=Saved.NEVER), identity))
            )

        return self.image.made(identity, new_image, filled=lambda image: tag.applied(image).map(lambda _: image)).bind(graphed)

    def stacked(self, identity: Identity, staging: Staging, scene: bpy.types.Scene, release: ExitStack) -> Outcome[None]:
        """Installs the input, routed entries and optional placement under the preview scene's lifetime."""
        width, height = staging.size
        greater = max(width, height)
        rasters = Some(staging.rasters.default_with(lambda: (raster := Raster(bounds=Region(right=width / greater, top=height / greater), shape=(height, width)), raster)))

        def copied(held: RoutedEntry, entry: bpy.types.SceneCompositorEffect) -> Outcome[None]:
            return joined(lambda snapshot, inputs: snapshot.apply(inputs).outcome, inputs_of(held.entry).bind(Snapshot.capture), inputs_of(entry)).bind(
                lambda _: restored(identity, entry, held.values).map(lambda _: None) if held.values is not None else Ok(None)
            )

        @cache
        def isolated(tree: bpy.types.NodeTree) -> Outcome[bpy.types.NodeTree]:
            """Copies the groups that can write files or publish viewers, preserving shared pure subgraphs."""

            def staged(children: tuple[tuple[str, bpy.types.NodeTree], ...]) -> Outcome[bpy.types.NodeTree]:
                outputs = tuple(node.name for node in tree.nodes if isinstance(node, bpy.types.CompositorNodeOutputFile | bpy.types.CompositorNodeViewer) and not node.mute)

                def redirected(copy: bpy.types.NodeTree) -> Outcome[bpy.types.NodeTree]:
                    return accumulated((*(written(copy.nodes[name], ("mute",), value=True) for name in outputs), *(group_set(copy.nodes[name], child) for name, child in children))).map(lambda _: copy)

                return (
                    tracked(release, bpy.data.node_groups.remove, option.of_optional(tree.copy()).to_result_with(partial(Fault.of, HostReason.REFUSED, tree, member="copy"))).bind(redirected)
                    if outputs or children
                    else Ok(tree)
                )

            def child(node: bpy.types.CompositorNodeGroup, group: bpy.types.NodeTree) -> Outcome[tuple[tuple[str, bpy.types.NodeTree], ...]]:
                return isolated(group).map(lambda copy: ((node.name, copy),) if copy != group else ())

            return accumulated(child(node, group) for node in tree.nodes if isinstance(node, bpy.types.CompositorNodeGroup) and (group := node.node_tree) is not None).bind(
                lambda branches: staged(tuple(row for branch in branches for row in branch))
            )

        with bpy.context.temp_override(scene=scene):
            return (
                option
                .of_optional(try_downcast(numpy.ndarray, staging.input))
                .map(lambda pixels: self.input_built(identity, pixels).bind(lambda group: added_entry(release, scene, group)).map(lambda _: None))
                .default_value(Ok(None))
                .bind(lambda _: accumulated(isolated(held.group).bind(lambda tree: added_entry(release, scene, tree)).bind(lambda entry: copied(held, entry)) for held in staging.entries))
                .bind(lambda _: staging.place(release, identity, staging.source, scene, rasters) if staging.place is not None else Ok(None))
            )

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
            def shown(item: bpy.types.Object, mesh: bpy.types.Mesh) -> None:
                def hidden() -> None:
                    item.hide_render = True

                undone(item, hidden)
                undone(mesh, mesh.materials.clear)
                item.hide_render = False
                seq.iter(mesh.materials.append)(staging.material.to_list())

            return SURFACE_OBJECTS[shape].placed(identity, scene).bind(lambda pair: catch(shown, exception=RuntimeError)(*pair).map_error(partial(Fault.of, HostReason.REFUSED, pair[0])))

        def aimed(scene: bpy.types.Scene, camera: bpy.types.Object, data: bpy.types.Camera) -> Outcome[None]:
            match staging.viewpoint:
                case CameraPose() as pose:
                    lens, transform = CAMERAS.get((pose, staging.source.render.engine), CAMERAS[pose, None])
                    return (
                        accumulated(Descriptor.resolve(bpy.types.Camera, (name,), bpy.types.FloatProperty).map(lambda clip: (clip.member, clip.prop.default)) for name in ("clip_start", "clip_end"))
                        .bind(lambda clips: paired(assigned(data, {**dict(clips), **lens}), assigned(camera, transform)))
                        .map(lambda _: None)
                    )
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
                    return written(scene, ("world",), held).map(lambda _: None)
                case graph:
                    return (
                        self.world
                        .created(identity, bpy.data.worlds.new, "Preview World")
                        .bind(lambda world: tree_of(world).bind(lambda tree: reconciled(graph, tree, identity)).bind(lambda _: written(scene, ("world",), world)))
                        .map(lambda _: None)
                    )

        def arranged(scene: bpy.types.Scene, optics: tuple[bpy.types.Object, bpy.types.Camera], light: tuple[bpy.types.Object, bpy.types.Light]) -> Outcome[bpy.types.Scene]:
            camera, lens = optics
            viewpoint = staging.viewpoint
            selected = viewpoint if isinstance(viewpoint, bpy.types.Object) and isinstance(viewpoint.data, bpy.types.Camera) else camera
            undone(scene, partial(setattr, scene, "camera", scene.camera))
            objects = scene.collection.objects
            linked = (
                catch(objects.link, exception=RuntimeError)(viewpoint).map_error(partial(Fault.of, HostReason.REFUSED, viewpoint)).map(lambda _: undone(viewpoint, partial(objects.unlink, viewpoint)))
                if isinstance(viewpoint, bpy.types.Object)
                else Ok(None)
            )

            return (
                paired(linked, staging.surface.map(lambda shape: surfaced(scene, shape)).default_value(Ok(None)))
                .bind(lambda _: written(scene, ("camera",), selected))
                .bind(lambda _: paired(lit(*light), aimed(scene, camera, lens), environment(scene)))
                .bind(lambda _: self.stacked(identity, staging, scene, release))
                .map(lambda _: scene)
            )

        def prepared(scene: bpy.types.Scene) -> Outcome[bpy.types.Scene]:
            release.enter_context(intermediate(identity, scene))
            source = staging.source
            sample = staging.time or SceneSample.of(source)
            width, height = staging.size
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
            }
            aspect = staging.rasters.map(lambda pair: float(pair[0].step[0] / pair[0].step[1])).default_value(1.0)
            return (
                paired(
                    assigned(scene, settings | {("render", "pixel_aspect_x"): max(1.0, aspect), ("render", "pixel_aspect_y"): max(1.0, 1.0 / aspect)}),
                    self.engine(source).bind(lambda snapshot: snapshot.apply(scene).outcome),
                )
                .map(lambda _: sample.apply(scene))
                .bind(lambda _: joined(partial(arranged, scene), CAMERA_OBJECT.placed(identity, scene), SUN_OBJECT.placed(identity, scene)))
            )

        with release:
            yield self.scene.created(identity, bpy.data.scenes.new, "Preview").bind(prepared)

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
    def ownerships(self) -> tuple[BlockOwnership, ...]:
        """Declarations for blocks created by staging and capture."""
        return (
            self.scene,
            self.world,
            self.image,
            self.input_group,
            CAPTURE,
            *(row for piece in SURFACE_OBJECTS.values() for row in (piece.objects, piece.data)),
            CAMERA_OBJECT.objects,
            CAMERA_OBJECT.data,
            SUN_OBJECT.objects,
            SUN_OBJECT.data,
        )

    def runtime_blocks(self, identity: Identity, /) -> tuple[bpy.types.ID, ...]:
        """Returns the service's runtime data held by this registration."""
        return tuple(block for owner in self.ownerships for block, _ in owner.held(identity) if block.is_runtime_data)

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Registers staging and capture ownership with render tracking."""
        return (RENDER_ORIGINS, INTERMEDIATES, *self.ownerships)


@dataclass(frozen=True, slots=True, kw_only=True)
class Sampling:
    """Ordered compositor inputs at a captured scene position and OCIO context."""

    scene: Handle[bpy.types.Scene]
    entries: tuple[tuple[str, Option[ContentHash]], ...]
    view: Option[DisplayView]
    frame: SceneSample
    timing: tuple[int, float, int, int]
    config_key: str
    config: PyOpenColorIO.Config = field(compare=False, repr=False)

    @classmethod
    def of(cls, config: PyOpenColorIO.Config, scene: bpy.types.Scene, entries: tuple[bpy.types.SceneCompositorEffect, ...], view: Option[DisplayView]) -> Outcome[Self]:
        """Returns the sampling of the entries at the scene's current frame, faulting where an entry's content fails to capture."""
        return fingerprinted(entries).map(
            lambda content: cls(
                scene=Handle.of(scene),
                entries=tuple(zip((entry.name for entry in entries), content, strict=True)),
                view=view,
                frame=SceneSample.of(scene),
                timing=cls.clock(scene),
                config_key=config.getCacheID(config.getCurrentContext()),
                config=config,
            )
        )

    @property
    def cached(self) -> bool:
        """Whether every entry's content hashed, so an equal later sampling reuses the published result."""
        return all(key.is_some() for _, key in self.entries)

    @staticmethod
    def clock(scene: bpy.types.Scene) -> tuple[int, float, int, int]:
        """Returns the native frame rate and time remapping parameters."""
        render = scene.render
        return render.fps, render.fps_base, render.frame_map_old, render.frame_map_new

    def sampled(self, identity: Identity, pixels: NDArray[numpy.float32], *, preview: PreviewScene | None = None) -> Outcome[NDArray[numpy.float32]]:
        """Renders the pixels through the entries and closes them through the view."""
        runner, config = preview or PreviewScene(), PyOpenColorIO.GetCurrentConfig()

        def resolved(scene: bpy.types.Scene) -> Outcome[NDArray[numpy.float32]]:
            entries = accumulated(
                option.of_optional(scene.compositor_effects.get(name)).to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member=name)) for name, _ in self.entries
            )

            def current(chosen: tuple[bpy.types.SceneCompositorEffect, ...]) -> Outcome[NDArray[numpy.float32]]:
                return (
                    fingerprinted(chosen)
                    .filter_with(lambda keys: keys == tuple(key for _, key in self.entries), lambda _: Fault.of(Reason.UNMET, scene, member="captured compositor entries"))
                    .bind(lambda _: runner.sampled(identity, scene, chosen, pixels, time=self.frame))
                )

            return entries.filter_with(
                lambda _: self.timing == self.clock(scene) and self.config_key == config.getCacheID(config.getCurrentContext()),
                lambda _: Fault.of(Reason.UNMET, scene, member="captured scene timing and color configuration"),
            ).bind(current)

        return self.scene.resolve().bind(resolved).bind(lambda values: self.view.map(lambda view: view.form(self.config, values)).default_value(Ok(values)))


# --- [COMPOSITION] ----------------------------------------------------------------------

SURFACE_OBJECTS: Final[Mapping[PreviewMesh, PreviewObject[bpy.types.Mesh]]] = MappingProxyType({
    shape: PreviewObject(
        data=Ownership(kind=bpy.types.Mesh, key=f"preview_{shape.name.lower()}", saved=Saved.NEVER), created=lambda data, name: data.meshes.new(name), seeded=shape.filled, rest=shape.rest
    )
    for shape in PreviewMesh
})
CAMERA_OBJECT: Final[PreviewObject[bpy.types.Camera]] = PreviewObject(
    data=Ownership(kind=bpy.types.Camera, key="preview_camera", saved=Saved.NEVER), created=lambda data, name: data.cameras.new(name), rest=FIXED_TRANSFORM
)
SUN_OBJECT: Final[PreviewObject[bpy.types.Light]] = PreviewObject(
    data=Ownership(kind=bpy.types.Light, key="preview_sun", saved=Saved.NEVER), created=lambda data, name: data.lights.new(name, type="SUN"), rest=FIXED_TRANSFORM
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Ambient", "CameraPose", "PreviewLighting", "PreviewMesh", "PreviewScene", "RoutedEntry", "Sampling", "Staging", "Studio", "White"]
