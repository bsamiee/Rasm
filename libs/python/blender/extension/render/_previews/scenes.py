"""Runtime preview scenes: the owned surfaces, camera, and key light every preview render reuses, the lighting staging them, their compositor stacks, and readback."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager, ExitStack
from enum import auto, Enum, StrEnum
from functools import cache, partial
import math
from pathlib import Path
from types import MappingProxyType
from typing import ClassVar, Final, Self

import bmesh
import bpy
from expression import Error, NOTHING, Nothing, Ok, Option, option, Some, try_downcast
from expression.collections import seq
from expression.extra.result import catch
from mathutils import Vector
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.imaging.color.processors import DisplayView
from rasm.imaging.files.multilayer import Multilayer
from rasm.imaging.geometry.frames import Raster, Region
from rasm.records import accumulated, Case, combined, Fault, joined, NonNegative, Outcome, paired, Reason
from rasm.rendering.outputs import Output

from ...data._ids.images import filled, loaded, Tag
from ...data._ids.ownership import kept_block, Ownership, Saved, tracked
from ...data._ids.store import Handle, IdName
from ...data._lifecycle.identity import Identity, Key
from ...data._lifecycle.registration import Acquisitions
from ...data._lifecycle.reports import Refusal
from ...data._rna.descriptors import Descriptor, Value, written
from ...data._rna.paths import rna, RnaPath, rooted, struct_at
from ...data._rna.properties import choices
from ...data._rna.snapshots import assigned, Snapshot
from ...nodes import functions
from ...nodes._desired import Graph
from ...nodes._graphs import Expr, group_input, Term
from ...nodes._interfaces import Interface, Socket
from ...nodes._trees import DATA_TYPES, group_set, nested, tree_of
from ...nodes.changes import made, reconciled
from ...scene._objects import bound_corners, owned_object
from ...scene._worlds import shaders
from ...scene.cameras import framed
from .._compositor.colors import COLOR_INPUT, COLOR_RESULT, with_alpha
from .._compositor.entries import added_entry, Enabled
from .._compositor.inputs import inputs_of
from .._outputs.formats import Colorspace, FileItem, FileItems, OutputFormat
from .._outputs.framing import RESOLUTION
from .._outputs.paths import Pathed
from .._outputs.results import intermediate, INTERMEDIATES, RENDER_ORIGINS
from .._sessions.engines import ENGINE_SAMPLES
from .._sessions.renders import native, reads_render, Render, RenderCall
from .._sessions.staging import StagedRender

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


class _Capture(StrEnum):
    """File Output item of a preview render, each value its file name part."""

    IMAGE = auto()
    VALUE = auto()
    COVERAGE = auto()


type Ambient = White | Studio
type Restoring = Callable[[], Outcome[None]]

# --- [CONSTANTS] ------------------------------------------------------------------------

_CAMERAS: Final[Mapping[tuple[CameraPose, str | None], tuple[Mapping[RnaPath, Value], Mapping[RnaPath, Value]]]] = MappingProxyType({
    (CameraPose.TOP, None): ({("type",): "ORTHO", ("ortho_scale",): 2.0}, {("location",): (0.0, 0.0, 2.0), ("rotation_euler",): (0.0, 0.0, 0.0)}),
    (CameraPose.PANORAMA, "CYCLES"): ({("type",): "PANO", ("panorama_type",): "EQUIRECTANGULAR"}, {("location",): (0.0, 0.0, 0.0), ("rotation_euler",): (math.pi / 2.0, 0.0, 0.0)}),
    (CameraPose.PANORAMA, None): ({("type",): "PERSP", ("lens",): 12.0}, {("location",): (0.0, 0.0, 0.0), ("rotation_euler",): (1.3, 0.0, 0.0)}),
    (CameraPose.FRONT, None): ({("type",): "PERSP", ("lens",): 45.0}, {("location",): (0.0, -4.0, 0.0), ("rotation_euler",): (math.pi / 2.0, 0.0, 0.0)}),
})
SURFACES: Final = choices(item for item in Descriptor.of(bpy.types.Material, ("preview_render_type",), bpy.types.EnumProperty).prop.enum_items if item.identifier in PreviewMesh.__members__)
_FIXED: Final[Mapping[RnaPath, Value]] = MappingProxyType({("location",): (0.0, 0.0, 0.0), ("rotation_euler",): (0.0, 0.0, 0.0), ("scale",): (1.0, 1.0, 1.0), ("hide_render",): False})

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


class _PreviewObject[D: bpy.types.Mesh | bpy.types.Camera | bpy.types.Light](msgspec.Struct, frozen=True, kw_only=True):
    """Owned preview object over owned data every preview render reuses, the data built by `created` from the session data and filled by `seeded`, the object placed at `rest`."""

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
        name = bpy.path.display_name(self.data.key)
        return owned_object((self.objects, self.data), name, partial(self.created, bpy.data, name), scene.collection, identity, seeded=self.seeded).bind(
            lambda pair: assigned(pair[0], self.rest).map(lambda _: pair)
        )


class RoutedEntry(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Source effect entry with own or routed group."""

    entry: bpy.types.SceneCompositorEffect
    group: bpy.types.NodeTree

    @classmethod
    def of(cls, source: bpy.types.Scene, enabled: Enabled) -> tuple[Self, ...]:
        """Returns enabled source entries with groups reading no scene render."""
        return tuple(
            cls(entry=entry, group=group)
            for entry in source.compositor_effects
            for group in option.of_optional(entry.node_group).to_list()
            if enabled.descriptor.read(entry) is True and not any(reads_render(node) for tree in nested((group,)) for node in tree.nodes)
        )


class PreviewStack(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Compositor entries of one preview render: the render input plane, ordered routed entries, and the placement adding entries after them."""

    routed: tuple[RoutedEntry, ...] = ()
    placing: Callable[[Identity, bpy.types.Scene, bpy.types.Scene, Option[tuple[Raster, Raster]]], Outcome[Restoring]] = lambda _identity, _source, _scene, _rasters: Ok(lambda: Ok(None))


class Staging(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Preview scene state of one render."""

    source: bpy.types.Scene
    input: tuple[int, int] | NDArray[numpy.float32]
    world: Graph | bpy.types.World
    sun: Mapping[RnaPath, Value] | bpy.types.Light
    stack: PreviewStack = PreviewStack()
    transparent: bool = True
    surface: Option[PreviewMesh] = NOTHING
    material: Option[bpy.types.Material] = NOTHING
    viewpoint: CameraPose | bpy.types.Object = CameraPose.TOP
    value: bool = False
    rasters: Option[tuple[Raster, Raster]] = NOTHING
    time: tuple[int, float] | None = None

    @property
    def size(self) -> tuple[int, int]:
        """Width and height of the actual input plane or rendered surface."""
        return (numpy.size(source, axis=1), numpy.size(source, axis=0)) if isinstance(source := self.input, numpy.ndarray) else (source[0], source[1])


class Readback(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """Associated compositor output in its colorspace with covered value AOV samples."""

    plane: NDArray[numpy.float32]
    colorspace: str
    values: Option[NDArray[numpy.float32]] = NOTHING
    covered: ClassVar[float] = 0.5

    @property
    def uniform(self) -> Option[float]:
        """Mean of the covered value samples within a thousandth of their magnitude, `Nothing` when they vary or none is covered."""
        return self.values.filter(lambda held: held.size > 0 and float(numpy.ptp(held)) <= 1e-3 * max(1.0, float(numpy.abs(held).max()))).map(lambda held: float(held.mean()))

    def formed(self, view: DisplayView, config: PyOpenColorIO.Config) -> Outcome[Self]:
        """Returns the readback with its plane formed through a view into the view's colorspace."""
        return view.image(config, self.plane, self.colorspace).map(lambda image: msgspec.structs.replace(self, plane=image.pixels, colorspace=image.colorspace))


# --- [SERVICES] -------------------------------------------------------------------------


class PreviewScene(msgspec.Struct, frozen=True, kw_only=True):
    """Owned preview scene and reused data its renders stage, each render running through `render`."""

    # --- [STATE]

    render: Render | StagedRender = native
    scene: ClassVar[Ownership[bpy.types.Scene]] = Ownership(kind=bpy.types.Scene, key="preview_scene", saved=Saved.NEVER)
    world: ClassVar[Ownership[bpy.types.World]] = Ownership(kind=bpy.types.World, key="preview_world", saved=Saved.NEVER)
    image: ClassVar[Ownership[bpy.types.Image]] = Ownership(kind=bpy.types.Image, key="preview_image", saved=Saved.NEVER)
    input_group: ClassVar[Ownership[bpy.types.NodeTree]] = Ownership(kind=bpy.types.CompositorNodeTree, key="preview_input", saved=Saved.NEVER)
    capture: ClassVar[Ownership[bpy.types.NodeTree]] = Ownership(kind=bpy.types.CompositorNodeTree, key="preview_capture", saved=Saved.NEVER)
    value: ClassVar[Key] = "value"

    # --- [STAGES]

    @staticmethod
    def engine(scene: bpy.types.Scene) -> Outcome[Snapshot]:
        """Captures the copied engine settings with preview samples replacing final samples."""
        samples = option.of_optional(ENGINE_SAMPLES.get(scene.render.engine))
        host = bpy.types.RenderSettings.bl_rna.properties
        captured = accumulated(Descriptor.resolve(bpy.types.Scene, final[:1], bpy.types.Property) for final, _preview in samples.to_list()).bind(
            lambda owners: Snapshot.capture(
                scene, Some((*(Descriptor(root=bpy.types.Scene, owner=("render",), prop=host[name]) for name in ("engine", "compositor_device", "compositor_precision")), *owners))
            )
        )
        previewed = accumulated(
            Descriptor.resolve(bpy.types.Scene, preview, bpy.types.Property).bind(
                lambda held: struct_at(scene, held.owner).map(lambda owner: (final, held.read(owner))).to_result_with(lambda: Fault.of(Reason.ABSENT, scene, member=rna(held.owner)))
            )
            for final, preview in samples.to_list()
        )

        def effective(snapshot: Snapshot, overrides: tuple[tuple[RnaPath, Value], ...]) -> Snapshot:
            values = dict(overrides)
            return msgspec.structs.replace(
                snapshot,
                tree=msgspec.structs.replace(
                    snapshot.tree,
                    rows=tuple((path, msgspec.structs.replace(owner, rows=tuple((name, values.get((*path, *name), value)) for name, value in owner.rows))) for path, owner in snapshot.tree.rows),
                ),
            )

        return combined(effective, captured, previewed)

    def input_built(self, identity: Identity, pixels: NDArray[numpy.float32]) -> Outcome[bpy.types.NodeTree]:
        """Returns the group reading pixels through a runtime image."""
        height, width, _ = pixels.shape
        tag = Tag(space=Some(bpy.data.colorspace.working_space), alpha=Some("PREMUL"))

        def built() -> Outcome[bpy.types.Image]:
            created = catch(bpy.data.images.new, exception=RuntimeError)("Preview Input", width=width, height=height, alpha=True, float_buffer=True)
            return kept_block(created.map_error(partial(Fault.of, Refusal.REFUSED, self.image.key)), lambda image: tag.applied(image).map(lambda _: image))

        def graphed(image: bpy.types.Image) -> Outcome[bpy.types.NodeTree]:
            source = Expr(kind=bpy.types.CompositorNodeImage, members={"image": IdName.of(image)}, socket="Image", socket_type=bpy.types.NodeSocketColor)
            face = Interface(outputs=(Socket(key="image", name="Image", kind=bpy.types.NodeSocketColor),))
            return (
                (Ok(None) if tuple(image.size) == (width, height) else catch(image.scale, exception=RuntimeError)(width, height).map_error(partial(Fault.of, Refusal.REFUSED, self.image.key)))
                .bind(lambda _: filled(image, pixels))
                .bind(lambda _: functions.built(self.input_group.key, face, {"image": source}, bpy.types.CompositorNodeTree, name=Some("Preview Input")))
                .bind(lambda group: made(msgspec.structs.replace(group, saved=Saved.NEVER), identity))
            )

        return self.image.made(identity, built).bind(graphed)

    def stacked(self, identity: Identity, staging: Staging, scene: bpy.types.Scene, release: ExitStack) -> Outcome[Restoring]:
        """Appends input and routed entries with their source inputs, removed when `release` closes, then runs the stack's placement, returning its removal."""
        stack = staging.stack
        width, height = staging.size
        greater = max(width, height)
        rasters = Some(staging.rasters.default_with(lambda: (raster := Raster(bounds=Region(right=width / greater, top=height / greater), shape=(height, width)), raster)))

        def copied(held: bpy.types.SceneCompositorEffect, entry: bpy.types.SceneCompositorEffect) -> Outcome[None]:
            return joined(lambda snapshot, inputs: snapshot.apply(inputs).outcome, inputs_of(held).bind(Snapshot.capture), inputs_of(entry)).map(lambda _: None)

        @cache
        def isolated(tree: bpy.types.NodeTree) -> Outcome[bpy.types.NodeTree]:
            """Copies the groups that can write files or publish viewers, preserving shared pure subgraphs."""

            def staged(children: tuple[tuple[str, bpy.types.NodeTree], ...]) -> Outcome[bpy.types.NodeTree]:
                outputs = tuple(node.name for node in tree.nodes if isinstance(node, bpy.types.CompositorNodeOutputFile | bpy.types.CompositorNodeViewer) and not node.mute)

                def redirected(copy: bpy.types.NodeTree) -> Outcome[bpy.types.NodeTree]:
                    return accumulated((*(written(copy.nodes[name], ("mute",), value=True) for name in outputs), *(group_set(copy.nodes[name], child) for name, child in children))).map(lambda _: copy)

                return (
                    tracked(release, bpy.data.node_groups.remove, option.of_optional(tree.copy()).to_result_with(partial(Fault.of, Refusal.REFUSED, tree, member="copy"))).bind(redirected)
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
                .bind(lambda _: accumulated(isolated(held.group).bind(lambda tree: added_entry(release, scene, tree)).bind(lambda entry: copied(held.entry, entry)) for held in stack.routed))
                .bind(lambda _: stack.placing(identity, staging.source, scene, rasters))
            )

    @contextmanager
    def staged(self, identity: Identity, staging: Staging) -> Generator[Outcome[bpy.types.Scene]]:
        """Stages one render, running each release step at exit in reverse with their faults held for the extension."""
        release = ExitStack()

        def undone(request: object, step: Callable[[], object]) -> None:
            release.callback(_released, identity, lambda: catch(step, exception=RuntimeError)().map_error(partial(Fault.of, Refusal.REFUSED, request)))

        def lit(light: bpy.types.Object, data: bpy.types.Light) -> Outcome[None]:
            def relit() -> None:
                light.data = data

            undone(light, relit)
            match staging.sun:
                case bpy.types.Light() as held:
                    return written(light, ("data",), held).map(lambda _: None)
                case members:
                    return assigned(light, members)

        def meshed(scene: bpy.types.Scene, shapes: tuple[tuple[PreviewMesh, tuple[bpy.types.Object, bpy.types.Mesh]], ...]) -> Outcome[None]:
            def shown(shape: PreviewMesh, item: bpy.types.Object, mesh: bpy.types.Mesh) -> None:
                def hidden() -> None:
                    item.hide_render = True

                undone(item, hidden)
                undone(mesh, mesh.materials.clear)
                mesh.materials.clear()
                item.hide_render = is_hidden = staging.surface != Some(shape)
                seq.iter(mesh.materials.append)(staging.material.filter(lambda _: not is_hidden).to_list())

            def linked(subject: bpy.types.Object) -> None:
                scene.collection.objects.link(subject)
                undone(subject, lambda: scene.collection.objects.unlink(subject))

            return accumulated((
                *(catch(shown, exception=RuntimeError)(shape, item, mesh).map_error(partial(Fault.of, Refusal.REFUSED, item)) for shape, (item, mesh) in shapes),
                *(catch(linked, exception=RuntimeError)(subject).map_error(partial(Fault.of, Refusal.REFUSED, scene)) for subject in (staging.viewpoint,) if isinstance(subject, bpy.types.Object)),
            )).map(lambda _: None)

        def aimed(scene: bpy.types.Scene, camera: bpy.types.Object, data: bpy.types.Camera) -> Outcome[None]:
            match staging.viewpoint:
                case CameraPose() as pose:
                    lens, transform = _CAMERAS.get((pose, staging.source.render.engine), _CAMERAS[pose, None])
                    return (
                        accumulated(Descriptor.resolve(bpy.types.Camera, (name,), bpy.types.FloatProperty).map(lambda clip: (clip.member, clip.prop.default)) for name in ("clip_start", "clip_end"))
                        .bind(lambda clips: paired(assigned(data, {**dict(clips), **lens}), assigned(camera, transform)))
                        .map(lambda _: None)
                    )
                case bpy.types.Object() as subject:
                    rotation = Vector((-0.55, 0.8, -0.5)).to_track_quat("-Z", "Y").to_euler()
                    with bpy.context.temp_override(scene=scene):
                        return paired(assigned(data, {("type",): "ORTHO"}), assigned(camera, {("rotation_euler",): (rotation.x, rotation.y, rotation.z)})).bind(
                            lambda _: framed(camera, bound_corners((subject,), graph := bpy.context.evaluated_depsgraph_get()).astype(numpy.float32), graph)
                        )

        def environment(scene: bpy.types.Scene) -> Outcome[None]:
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

        def arranged(
            scene: bpy.types.Scene,
            pieces: tuple[tuple[tuple[PreviewMesh, tuple[bpy.types.Object, bpy.types.Mesh]], ...], tuple[bpy.types.Object, bpy.types.Camera], tuple[bpy.types.Object, bpy.types.Light]],
        ) -> Outcome[bpy.types.Scene]:
            shapes, (camera, lens), (light, data) = pieces
            return (
                paired(meshed(scene, shapes), written(scene, ("camera",), camera))
                .bind(lambda _: paired(lit(light, data), aimed(scene, camera, lens), environment(scene)))
                .bind(lambda _: self.stacked(identity, staging, scene, release))
                .map(lambda restoring: release.callback(_released, identity, restoring))
                .map(lambda _: scene)
            )

        def prepared(scene: bpy.types.Scene) -> Outcome[bpy.types.Scene]:
            release.enter_context(intermediate(identity, scene))
            source = staging.source
            frame, subframe = staging.time or (source.frame_current, source.frame_subframe)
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
                .map(lambda _: scene.frame_set(frame, subframe=subframe))
                .bind(
                    lambda _: paired(
                        accumulated(_SURFACES[shape].placed(identity, scene).map(lambda pair: (shape, pair)) for shape in staging.surface.to_list()),
                        _CAMERA.placed(identity, scene),
                        _SUN.placed(identity, scene),
                    )
                )
                .bind(lambda pieces: arranged(scene, pieces))
            )

        with release:
            yield self.scene.created(identity, bpy.data.scenes.new, "Preview").bind(prepared)

    # --- [READBACK]

    def rendered(self, identity: Identity, staging: Staging) -> Outcome[Readback]:
        """Renders staging and reads image and value AOV from File Output files."""
        size = staging.size

        def declared(scene: bpy.types.Scene, value: Option[str], output: OutputFormat, *, paths: Mapping[_Capture, Path]) -> Outcome[None]:
            image = group_input(COLOR_INPUT.key, bpy.types.NodeSocketColor)
            domain = Expr(kind=bpy.types.CompositorNodeBlankImage, inputs=(("Size", size),), socket="Image", socket_type=bpy.types.NodeSocketColor, key=Some("domain"))
            passes = value.map(lambda name: {_Capture.VALUE: name, _Capture.COVERAGE: "Alpha"}).default_value({})
            sources: dict[_Capture, Expr] = {
                _Capture.IMAGE: with_alpha(
                    Expr(kind=bpy.types.ShaderNodeMixRGB, inputs=(("Fac", 1.0), ("Color1", domain), ("Color2", image)), socket="Color", socket_type=bpy.types.NodeSocketColor), image["Alpha"]
                ),
                **{key: Expr(kind=bpy.types.CompositorNodeRLayers, members={"scene": IdName.of(scene)}, socket=socket) for key, socket in passes.items()},
            }

            files = Expr(
                kind=bpy.types.CompositorNodeOutputFile,
                inputs=tuple(sources.items()),
                members={Pathed.directory.path: bpy.app.tempdir, Pathed.file_name.path: "", **output.members(("format",))},
                content=Some(FileItems(items={key: FileItem(name=paths[key].stem, socket_type=DATA_TYPES[term.socket_type]) for key, term in sources.items()})),
            )
            return (
                functions
                .built(
                    self.capture.key, Interface(inputs=(COLOR_INPUT,), outputs=(COLOR_RESULT,)), {COLOR_RESULT.key: image.keeping(files)}, bpy.types.CompositorNodeTree, name=Some("Preview Capture")
                )
                .map(lambda group: msgspec.structs.replace(group, saved=Saved.NEVER))
                .bind(lambda group: made(group, identity))
                .bind(lambda tree: added_entry(release, scene, tree))
                .map(lambda _: None)
            )

        def stored() -> Outcome[OutputFormat]:
            linear = Colorspace(name=bpy.data.colorspace.working_space)
            return OutputFormat.exr(Output.DATA, layered=False).map(lambda held: msgspec.structs.replace(held, color_mode="RGBA", color_management="OVERRIDE", linear_colorspace_settings=linear))

        def covered(values: NDArray[numpy.float32], coverage: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
            mask = coverage[..., 0] > Readback.covered
            return values[..., 0][mask] / coverage[..., 0][mask]

        def readback(paths: Mapping[_Capture, Path]) -> Outcome[Readback]:
            def read(key: _Capture, channels: tuple[str, ...]) -> Outcome[NDArray[numpy.float32]]:
                return Multilayer.read(paths[key]).bind(lambda file: file.picked(("",), channels))

            sampled = combined(lambda value, coverage: Some(covered(value, coverage)), read(_Capture.VALUE, ("R",)), read(_Capture.COVERAGE, ("R",))) if staging.value else Ok(NOTHING)
            return combined(lambda plane, sampled: Readback(plane=plane, colorspace=bpy.data.colorspace.working_space, values=sampled), read(_Capture.IMAGE, ("R", "G", "B", "A")), sampled)

        def captured(scene: bpy.types.Scene) -> Outcome[Readback]:
            paths = {key: Path(bpy.app.tempdir, f"{scene.session_uid}_{self.capture.key}_{key}.exr") for key in _Capture}
            value = Some(identity.identifier(self.value)) if staging.value else NOTHING
            release.callback(_released, identity, partial(_unlinked, paths))
            match value:
                case Some(name):
                    aovs = scene.view_layers[0].aovs
                    aov = aovs.add()
                    release.callback(aovs.remove, aov)
                    aov.name, aov.type = name, "VALUE"
                case Nothing():
                    pass
            return (
                stored()
                .bind(lambda output: declared(scene, value, output, paths=paths))
                .bind(lambda _: _unlinked(paths))
                .bind(lambda _: self.render.rendered(identity, scene, RenderCall(), rasters=staging.rasters) if isinstance(self.render, StagedRender) else self.render(identity, scene, RenderCall()))
                .bind(lambda _: readback(paths))
            )

        with intermediate(identity, staging.source), ExitStack() as release, self.staged(identity, staging) as staged:
            return staged.bind(captured)

    def sampled(self, identity: Identity, scene: bpy.types.Scene, entries: tuple[bpy.types.SceneCompositorEffect, ...], pixels: NDArray[numpy.float32]) -> Outcome[NDArray[numpy.float32]]:
        """Renders float pixels through entries without adding formation."""
        channels = pixels.shape[2]
        lighting = PreviewLighting()
        stack = PreviewStack(routed=tuple(RoutedEntry(entry=entry, group=group) for entry in entries for group in option.of_optional(entry.node_group).to_list()))
        return (
            lighting
            .prepared()
            .bind(lambda prepared: self.rendered(identity, Staging(source=scene, input=pixels, world=prepared[0], sun=lighting.sun, stack=stack)))
            .map(lambda readback: readback.plane[..., :channels])
        )

    def sampled_from(self, identity: Identity, source: Handle[bpy.types.Scene], entries: tuple[str, ...], pixels: NDArray[numpy.float32]) -> Outcome[NDArray[numpy.float32]]:
        """Resolves a deferred scene and ordered entry names before sampling, retaining missing-source faults."""
        match source.resolve():
            case Ok(scene):
                held = {entry.name: entry for entry in scene.compositor_effects}
                return accumulated(option.of_optional(held.get(name)).to_result_with(partial(Fault.of, Reason.ABSENT, scene.compositor_effects, member=name)) for name in entries).bind(
                    lambda chosen: self.sampled(identity, scene, chosen, pixels)
                )
            case Error(faults):
                return Error(faults)

    # --- [REGISTRATION]

    def acquisitions(self, _identity: Identity) -> Acquisitions:
        """Returns owned preview scene, world, input, capture, surfaces, camera, and light."""
        return (
            RENDER_ORIGINS,
            INTERMEDIATES,
            self.scene,
            self.world,
            self.image,
            self.input_group,
            self.capture,
            *(row for piece in _SURFACES.values() for row in (piece.objects, piece.data)),
            _CAMERA.objects,
            _CAMERA.data,
            _SUN.objects,
            _SUN.data,
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def _released(identity: Identity, step: Callable[[], Outcome[object]]) -> None:
    """Runs one release step, logging its faults."""
    identity.reports.faulted(step())


def _unlinked(paths: Mapping[_Capture, Path]) -> Outcome[None]:
    """Deletes capture files a render writes, absent ones included."""
    return accumulated(catch(path.unlink, exception=OSError)(missing_ok=True).map_error(partial(Fault.of, Reason.UNWRITABLE, path)) for path in paths.values()).map(lambda _: None)


# --- [COMPOSITION] ----------------------------------------------------------------------

_SURFACES: Final[Mapping[PreviewMesh, _PreviewObject[bpy.types.Mesh]]] = MappingProxyType({
    shape: _PreviewObject(
        data=Ownership(kind=bpy.types.Mesh, key=f"preview_{shape.name.lower()}", saved=Saved.NEVER), created=lambda data, name: data.meshes.new(name), seeded=shape.filled, rest=shape.rest
    )
    for shape in PreviewMesh
})
_CAMERA: Final[_PreviewObject[bpy.types.Camera]] = _PreviewObject(
    data=Ownership(kind=bpy.types.Camera, key="preview_camera", saved=Saved.NEVER), created=lambda data, name: data.cameras.new(name), rest=_FIXED
)
_SUN: Final[_PreviewObject[bpy.types.Light]] = _PreviewObject(
    data=Ownership(kind=bpy.types.Light, key="preview_sun", saved=Saved.NEVER), created=lambda data, name: data.lights.new(name, type="SUN"), rest=_FIXED
)

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["SURFACES", "Ambient", "CameraPose", "PreviewLighting", "PreviewMesh", "PreviewScene", "PreviewStack", "Readback", "Restoring", "RoutedEntry", "Staging", "Studio", "White"]
