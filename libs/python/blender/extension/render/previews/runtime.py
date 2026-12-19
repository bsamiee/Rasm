"""Preview runtime: zero-EXR GUI viewer readback, single-pass headless/AOV fallback, ShaderNodeMix RGBA graphs, PreviewRuntime.sample, Sampling, and node target renders."""

from collections.abc import Callable, Generator, Mapping
from contextlib import contextmanager, ExitStack
from enum import auto, Enum, StrEnum
from functools import cache, partial, reduce
import itertools
import math
from pathlib import Path
from types import MappingProxyType
from typing import Annotated, ClassVar, Final, Self

import bmesh
import bpy
from expression import Error, NOTHING, Nothing, Ok, Option, option, Some, try_downcast
from expression.collections import seq
from expression.extra.result import catch
import gpu
from mathutils import Vector
import msgspec
import numpy
from numpy.typing import NDArray
import PyOpenColorIO

from rasm.imaging.color.processors import DisplayView, WorkingSpace
from rasm.imaging.files.buffers import applied
from rasm.imaging.files.multilayer import Multilayer
from rasm.imaging.geometry.frames import Raster, Region
from rasm.records import accumulated, Case, combined, ContentHash, Fault, joined, label, NonNegative, Outcome, paired, Reason
from rasm.rendering.outputs import Output

from ...data.ids.ids import Handle, IdName
from ...data.ids.images import filled, loaded, read_pixels_into, Tag
from ...data.ids.ownership import kept_block, Ownership, Saved, tracked
from ...data.lifecycle.identity import Identity, Key
from ...data.lifecycle.registration import Acquisitions
from ...data.rna.descriptors import Descriptor, Value, written
from ...data.rna.paths import rna, RnaPath, rooted, struct_at
from ...data.rna.properties import case_choices, choices, enum_choices
from ...data.rna.snapshots import assigned, Snapshot
from ...errors import HostReason
from ...nodes import expressions
from ...nodes.graph import Expr, Graph, group_input, Members, Term, typed_mix
from ...nodes.interface import DATA_TYPES, Interface, Socket, socket_at
from ...nodes.reconcile import active_output, created, endpoints, group_set, group_tree, Holder, linked_sockets, made, nested, reconciled, tree_of
from ...scene.cameras import framed
from ...scene.materials import Clay, shaded
from ...scene.objects import bound_corners, owned_object
from ...scene.worlds import shaders
from ...ui.elements.panels import Preference
from ..color.buffers import space_processor
from ..color.spaces import viewed
from ..compositor.color_ops import COLOR_INPUT, COLOR_RESULT, with_alpha
from ..compositor.effects import added_entry, Enabled, inputs_of
from ..compositor.optics import rate
from ..outputs.formats import Colorspace, FileItem, FileItems, OutputFormat
from ..outputs.framing import RESOLUTION
from ..outputs.paths import Pathed
from ..outputs.results import intermediate, INTERMEDIATES, RENDER_ORIGINS
from ..sessions.execution import ENGINE_SAMPLES, native, reads_render, Render, RenderCall
from ..sessions.staging import StagedRender
from .fingerprints import CLAY, fingerprinted, Position, PreviewScope, PreviewTarget, RenderKind, SWATCH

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


class CaptureItem(StrEnum):
    """File Output item of a single-pass preview fallback render, each value its file name part."""

    IMAGE = auto()
    VALUE = auto()
    COVERAGE = auto()


type Ambient = White | Studio
type Restoring = Callable[[], Outcome[None]]

# --- [CONSTANTS] ------------------------------------------------------------------------

CAMERAS: Final[Mapping[tuple[CameraPose, str | None], tuple[Mapping[RnaPath, Value], Mapping[RnaPath, Value]]]] = MappingProxyType({
    (CameraPose.TOP, None): ({("type",): "ORTHO", ("ortho_scale",): 2.0}, {("location",): (0.0, 0.0, 2.0), ("rotation_euler",): (0.0, 0.0, 0.0)}),
    (CameraPose.PANORAMA, "CYCLES"): ({("type",): "PANO", ("panorama_type",): "EQUIRECTANGULAR"}, {("location",): (0.0, 0.0, 0.0), ("rotation_euler",): (math.pi / 2.0, 0.0, 0.0)}),
    (CameraPose.PANORAMA, None): ({("type",): "PERSP", ("lens",): 12.0}, {("location",): (0.0, 0.0, 0.0), ("rotation_euler",): (1.3, 0.0, 0.0)}),
    (CameraPose.FRONT, None): ({("type",): "PERSP", ("lens",): 45.0}, {("location",): (0.0, -4.0, 0.0), ("rotation_euler",): (math.pi / 2.0, 0.0, 0.0)}),
})
SURFACES: Final = choices(item for item in Descriptor.of(bpy.types.Material, ("preview_render_type",), bpy.types.EnumProperty).prop.enum_items if item.identifier in PreviewMesh.__members__)
FIXED_TRANSFORM: Final[Mapping[RnaPath, Value]] = MappingProxyType({("location",): (0.0, 0.0, 0.0), ("rotation_euler",): (0.0, 0.0, 0.0), ("scale",): (1.0, 1.0, 1.0), ("hide_render",): False})
CLAY_AIM: Final = Vector((0.3, -0.6, 0.9)).normalized().to_track_quat("Z", "Y").to_euler()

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


DEFAULT_LIGHTING: Final = PreviewLighting()


class NodePreviews(bpy.types.PropertyGroup):
    """Node preview settings of extension preferences, the previews rendering under their lighting and drawing by their thumbnail members."""

    enabled: Annotated[bool, bpy.props.BoolProperty(name="Show Previews", description="Thumbnails over node editor nodes", default=True)]
    automatic: Annotated[bool, bpy.props.BoolProperty(name="Auto Update", description="Changed nodes render again", default=True)]
    scope: Annotated[str, bpy.props.EnumProperty(name="Scope", description="Nodes that take a thumbnail", items=enum_choices(PreviewScope))]
    every: Annotated[bool, bpy.props.BoolProperty(name="All Linked Outputs", description="Every linked output side by side")]
    frames: Annotated[bool, bpy.props.BoolProperty(name="Follow Frame", description="Render again on frame change and during playback")]
    fields: Annotated[bool, bpy.props.BoolProperty(name="Field Nodes", description="Shader nodes of geometry trees as swatches", default=True)]
    surface: Annotated[str, bpy.props.EnumProperty(name="Surface", description="Shader preview surface", items=SURFACES, default=DEFAULT_LIGHTING.surface.name)]
    ambient: Annotated[str, bpy.props.EnumProperty(name="Ambient", description="Shader preview ambient light", items=case_choices(Ambient), default=Studio.__name__)]
    world: Annotated[str, bpy.props.StringProperty(name="World", description="Studio light environment", default=Studio().name)]
    strength: Annotated[float, bpy.props.FloatProperty(name="World Light", description="Ambient light strength", min=0.0, max=10.0, default=DEFAULT_LIGHTING.strength)]
    key: Annotated[float, bpy.props.FloatProperty(name="Key Light", description="Key sun strength", min=0.0, max=20.0, default=DEFAULT_LIGHTING.key)]
    scale: Annotated[float, bpy.props.FloatProperty(name="Thumbnail Size", description="Share of node width", subtype="FACTOR", min=0.25, max=3.0, default=1.0)]
    position: Annotated[str, bpy.props.EnumProperty(name="Position", description="Node side holding thumbnail", items=enum_choices(Position))]
    use_enlarge: Annotated[bool, bpy.props.BoolProperty(name="Enlarge Active Node", description="Active node thumbnail larger on top")]
    enlarge: Annotated[float, bpy.props.FloatProperty(name="Enlarge", description="Active node scale while enlarged", min=1.25, max=6.0, default=2.5)]
    checker: Annotated[bool, bpy.props.BoolProperty(name="Checkerboard", description="Theme checker behind thumbnails")]
    show_values: Annotated[bool, bpy.props.BoolProperty(name="Show Values", description="Number on uniform swatches", default=True)]
    limit: Annotated[int, bpy.props.IntProperty(name="Cached Thumbnails", description="Thumbnails kept in GPU memory and on disk", min=16, max=4096, default=256)]

    @property
    def lighting(self) -> PreviewLighting:
        """Shader preview lighting."""
        ambient = msgspec.convert({"kind": self.ambient, "name": self.world}, Ambient.__value__)
        return PreviewLighting(surface=PreviewMesh[self.surface], ambient=ambient, strength=self.strength, key=self.key)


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
    """Compositor entries of one preview render: ordered routed entries and the placement adding entries after them."""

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
    """Owned preview scene with zero-EXR GUI `CompositorNodeViewer` readback and single-pass `CompositorNodeOutputFile` fallback."""

    # --- [STATE]

    render: Render | StagedRender = native
    scene: ClassVar[Ownership[bpy.types.Scene]] = Ownership(kind=bpy.types.Scene, key="preview_scene", saved=Saved.NEVER)
    world: ClassVar[Ownership[bpy.types.World]] = Ownership(kind=bpy.types.World, key="preview_world", saved=Saved.NEVER)
    image: ClassVar[Ownership[bpy.types.Image]] = Ownership(kind=bpy.types.Image, key="preview_image", saved=Saved.NEVER)
    input_group: ClassVar[Ownership[bpy.types.NodeTree]] = Ownership(kind=bpy.types.CompositorNodeTree, key="preview_input", saved=Saved.NEVER)
    capture: ClassVar[Ownership[bpy.types.NodeTree]] = Ownership(kind=bpy.types.CompositorNodeTree, key="preview_capture", saved=Saved.NEVER)
    viewer_capture: ClassVar[Ownership[bpy.types.NodeTree]] = Ownership(kind=bpy.types.CompositorNodeTree, key="preview_viewer", saved=Saved.NEVER)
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
            created_img = catch(bpy.data.images.new, exception=RuntimeError)("Preview Input", width=width, height=height, alpha=True, float_buffer=True)
            return kept_block(created_img.map_error(partial(Fault.of, HostReason.REFUSED, self.image.key)), lambda image: tag.applied(image).map(lambda _: image))

        def graphed(image: bpy.types.Image) -> Outcome[bpy.types.NodeTree]:
            source = Expr(kind=bpy.types.CompositorNodeImage, members={"image": IdName.of(image)}, socket="Image", socket_type=bpy.types.NodeSocketColor)
            face = Interface(outputs=(Socket(key="image", name="Image", kind=bpy.types.NodeSocketColor),))
            return (
                (Ok(None) if tuple(image.size) == (width, height) else catch(image.scale, exception=RuntimeError)(width, height).map_error(partial(Fault.of, HostReason.REFUSED, self.image.key)))
                .bind(lambda _: filled(image, pixels))
                .bind(lambda _: expressions.built(self.input_group.key, face, {"image": source}, bpy.types.CompositorNodeTree, name=Some("Preview Input")))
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
                .bind(lambda _: accumulated(isolated(held.group).bind(lambda tree: added_entry(release, scene, tree)).bind(lambda entry: copied(held.entry, entry)) for held in stack.routed))
                .bind(lambda _: stack.placing(identity, staging.source, scene, rasters))
            )

    @contextmanager
    def staged(self, identity: Identity, staging: Staging) -> Generator[Outcome[bpy.types.Scene]]:
        """Stages one preview render without setting `compositor_proxy_use_preview_scale` or `save_output=False`."""
        release = ExitStack()

        def undone(request: object, step: Callable[[], object]) -> None:
            release.callback(released_step, identity, lambda: catch(step, exception=RuntimeError)().map_error(partial(Fault.of, HostReason.REFUSED, request)))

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
                *(catch(shown, exception=RuntimeError)(shape, item, mesh).map_error(partial(Fault.of, HostReason.REFUSED, item)) for shape, (item, mesh) in shapes),
                *(catch(linked, exception=RuntimeError)(subject).map_error(partial(Fault.of, HostReason.REFUSED, scene)) for subject in (staging.viewpoint,) if isinstance(subject, bpy.types.Object)),
            )).map(lambda _: None)

        def aimed(scene: bpy.types.Scene, camera: bpy.types.Object, data: bpy.types.Camera) -> Outcome[None]:
            match staging.viewpoint:
                case CameraPose() as pose:
                    lens, transform = CAMERAS.get((pose, staging.source.render.engine), CAMERAS[pose, None])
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
                .map(lambda restoring: release.callback(released_step, identity, restoring))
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
                        accumulated(SURFACE_OBJECTS[shape].placed(identity, scene).map(lambda pair: (shape, pair)) for shape in staging.surface.to_list()),
                        CAMERA_OBJECT.placed(identity, scene),
                        SUN_OBJECT.placed(identity, scene),
                    )
                )
                .bind(lambda pieces: arranged(scene, pieces))
            )

        with release:
            yield self.scene.created(identity, bpy.data.scenes.new, "Preview").bind(prepared)

    # --- [READBACK]

    def rendered(self, identity: Identity, staging: Staging) -> Outcome[Readback]:
        """Renders staging using zero-EXR GUI `CompositorNodeViewer` readback when available, with single-pass `CompositorNodeOutputFile` fallback for background mode and value AOVs."""
        size = staging.size

        def domain_image() -> tuple[Expr, Expr]:
            image = group_input(COLOR_INPUT.key, bpy.types.NodeSocketColor)
            domain = Expr(kind=bpy.types.CompositorNodeBlankImage, inputs=(("Size", size),), socket="Image", socket_type=bpy.types.NodeSocketColor, key=Some("domain"))
            fitted_rgba = with_alpha(typed_mix(bpy.types.NodeSocketColor, 1.0, domain, image, blend="MIX"), image["Alpha"])
            return image, fitted_rgba

        def execute_render(scene: bpy.types.Scene) -> Outcome[object]:
            return self.render.rendered(identity, scene, RenderCall(), rasters=staging.rasters) if isinstance(self.render, StagedRender) else self.render(identity, scene, RenderCall())

        def gui_viewer_readback(scene: bpy.types.Scene, release: ExitStack) -> Outcome[Option[Readback]]:
            """Zero-EXR GUI fast path: routes final RGBA into `CompositorNodeViewer` and reads `scene.viewer_image` in memory."""
            image, fitted_rgba = domain_image()
            viewer_node = Expr(kind=bpy.types.CompositorNodeViewer, inputs=(("Image", fitted_rgba),), key=Some("viewer"))
            group_built = (
                expressions
                .built(
                    self.viewer_capture.key,
                    Interface(inputs=(COLOR_INPUT,), outputs=(COLOR_RESULT,)),
                    {COLOR_RESULT.key: image.keeping(viewer_node)},
                    bpy.types.CompositorNodeTree,
                    name=Some("Preview Viewer"),
                )
                .map(lambda group: msgspec.structs.replace(group, saved=Saved.NEVER))
                .bind(lambda group: made(group, identity))
                .bind(lambda tree: added_entry(release, scene, tree))
            )

            def read_viewer(_: object) -> Outcome[Option[Readback]]:
                viewer = scene.viewer_image
                if viewer is None or not viewer.has_data:
                    return Ok(NOTHING)
                width, height = int(viewer.size[0]), int(viewer.size[1])
                if (width, height) != size or viewer.channels < 4:
                    return Ok(NOTHING)
                buf = numpy.empty((height, width, viewer.channels), dtype=numpy.float32)
                return read_pixels_into(viewer, buf).map(lambda raw: Some(Readback(plane=numpy.ascontiguousarray(raw[::-1, :, :4], dtype=numpy.float32), colorspace=bpy.data.colorspace.working_space)))

            return group_built.bind(lambda _: execute_render(scene)).bind(read_viewer)

        def file_output_readback(scene: bpy.types.Scene, release: ExitStack) -> Outcome[Readback]:
            """Truthful single-pass `CompositorNodeOutputFile` fallback for background mode, value AOVs, or viewer-size mismatch."""

            def declared(value: Option[str], output: OutputFormat, *, paths: Mapping[CaptureItem, Path]) -> Outcome[None]:
                image, fitted_rgba = domain_image()
                passes = value.map(lambda name: {CaptureItem.VALUE: name, CaptureItem.COVERAGE: "Alpha"}).default_value({})
                sources: dict[CaptureItem, Expr] = {
                    CaptureItem.IMAGE: fitted_rgba,
                    **{key: Expr(kind=bpy.types.CompositorNodeRLayers, members={"scene": IdName.of(scene)}, socket=socket) for key, socket in passes.items()},
                }
                files = Expr(
                    kind=bpy.types.CompositorNodeOutputFile,
                    inputs=tuple(sources.items()),
                    members={Pathed.directory.path: bpy.app.tempdir, Pathed.file_name.path: "", **output.members(("format",))},
                    content=Some(FileItems(items={key: FileItem(name=paths[key].stem, socket_type=DATA_TYPES[term.socket_type]) for key, term in sources.items()})),
                )
                return (
                    expressions
                    .built(
                        self.capture.key,
                        Interface(inputs=(COLOR_INPUT,), outputs=(COLOR_RESULT,)),
                        {COLOR_RESULT.key: image.keeping(files)},
                        bpy.types.CompositorNodeTree,
                        name=Some("Preview Capture"),
                    )
                    .map(lambda group: msgspec.structs.replace(group, saved=Saved.NEVER))
                    .bind(lambda group: made(group, identity))
                    .bind(lambda tree: added_entry(release, scene, tree))
                    .map(lambda _: None)
                )

            def stored() -> Outcome[OutputFormat]:
                linear = Colorspace(name=bpy.data.colorspace.working_space)
                return OutputFormat.exr(Output.DATA, layered=False).map(
                    lambda held: msgspec.structs.replace(held, color_mode="RGBA", color_management="OVERRIDE", use_exr_interleave=False, linear_colorspace_settings=linear)
                )

            def covered(values: NDArray[numpy.float32], coverage: NDArray[numpy.float32]) -> NDArray[numpy.float32]:
                mask = coverage[..., 0] > Readback.covered
                return values[..., 0][mask] / coverage[..., 0][mask]

            def readback(paths: Mapping[CaptureItem, Path]) -> Outcome[Readback]:
                def read_item(key: CaptureItem, channels: tuple[str, ...]) -> Outcome[NDArray[numpy.float32]]:
                    return Multilayer.read(paths[key]).bind(lambda file: file.picked(("",), channels))

                sampled = combined(lambda val, cov: Some(covered(val, cov)), read_item(CaptureItem.VALUE, ("R",)), read_item(CaptureItem.COVERAGE, ("R",))) if staging.value else Ok(NOTHING)
                return combined(lambda plane, values: Readback(plane=plane, colorspace=bpy.data.colorspace.working_space, values=values), read_item(CaptureItem.IMAGE, ("R", "G", "B", "A")), sampled)

            paths = {key: Path(bpy.app.tempdir, f"{scene.session_uid}_{self.capture.key}_{key}.exr") for key in CaptureItem}
            value = Some(identity.identifier(self.value)) if staging.value else NOTHING
            release.callback(released_step, identity, partial(unlinked_captures, paths))
            match value:
                case Some(name):
                    aovs = scene.view_layers[0].aovs
                    aov = aovs.add()
                    release.callback(aovs.remove, aov)
                    aov.name, aov.type = name, "VALUE"
                case Nothing():
                    pass
            return stored().bind(lambda output: declared(value, output, paths=paths)).bind(lambda _: unlinked_captures(paths)).bind(lambda _: execute_render(scene)).bind(lambda _: readback(paths))

        def captured(scene: bpy.types.Scene) -> Outcome[Readback]:
            if not bpy.app.background and not staging.value:
                with ExitStack() as viewer_release:
                    fast = gui_viewer_readback(scene, viewer_release)
                match fast:
                    case Ok(Some(result)):
                        return Ok(result)
                    case Error(faults):
                        return Error(faults)
                    case Ok(Nothing()):
                        pass
            with ExitStack() as fallback_release:
                return file_output_readback(scene, fallback_release)

        with intermediate(identity, staging.source), self.staged(identity, staging) as staged:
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
        """Returns owned preview scene, world, input, capture, viewer, surfaces, camera, and light."""
        return (
            RENDER_ORIGINS,
            INTERMEDIATES,
            self.scene,
            self.world,
            self.image,
            self.input_group,
            self.capture,
            self.viewer_capture,
            *(row for piece in SURFACE_OBJECTS.values() for row in (piece.objects, piece.data)),
            CAMERA_OBJECT.objects,
            CAMERA_OBJECT.data,
            SUN_OBJECT.objects,
            SUN_OBJECT.data,
        )


class PreviewRuntime(msgspec.Struct, frozen=True, kw_only=True):
    """High-level preview sampling runtime shared across LUT baking, metering, and tone response scopes."""

    preview: PreviewScene = PreviewScene()

    def sample(
        self, identity: Identity, scene: bpy.types.Scene, entries: tuple[bpy.types.SceneCompositorEffect, ...], plane: NDArray[numpy.float32], *, working: WorkingSpace | str | None = None
    ) -> Outcome[NDArray[numpy.float32]]:
        """Samples `plane` through `entries`, converting cleanly to/from `working` when specified."""
        config = PyOpenColorIO.GetCurrentConfig()
        host_working = str(bpy.data.colorspace.working_space)
        if working is None:
            return self.preview.sampled(identity, scene, entries, plane)
        return paired(space_processor(config, working, host_working), space_processor(config, host_working, working)).bind(
            lambda procs: self.preview.sampled(identity, scene, entries, plane if procs[0].isNoOp() else applied(procs[0], plane)).map(lambda out: out if procs[1].isNoOp() else applied(procs[1], out))
        )

    def acquisitions(self, identity: Identity) -> Acquisitions:
        """Acquires the underlying `PreviewScene`."""
        return self.preview.acquisitions(identity)


class Sampling(msgspec.Struct, frozen=True, kw_only=True):
    """Entries of one scene at its frame and rate in stack order, each paired with its content hash, closed through a display view."""

    scene: Handle[bpy.types.Scene]
    entries: tuple[tuple[str, Option[ContentHash]], ...]
    view: Option[DisplayView]
    frame: tuple[float, float]
    config: str

    @classmethod
    def of(cls, config: PyOpenColorIO.Config, scene: bpy.types.Scene, entries: tuple[bpy.types.SceneCompositorEffect, ...], view: Option[DisplayView]) -> Outcome[Self]:
        """Returns the sampling of the entries at the scene's current frame, faulting where an entry's content fails to capture."""
        return fingerprinted(entries).map(
            lambda content: cls(
                scene=Handle.of(scene),
                entries=tuple(zip((entry.name for entry in entries), content, strict=True)),
                view=view,
                frame=(scene.frame_current_final, rate(scene)),
                config=config.getCacheID(),
            )
        )

    @property
    def cached(self) -> bool:
        """Whether every entry's content hashed, so an equal later sampling reuses the published result."""
        return all(key.is_some() for _, key in self.entries)

    def sampled(self, identity: Identity, pixels: NDArray[numpy.float32], *, preview: PreviewScene | None = None) -> Outcome[NDArray[numpy.float32]]:
        """Renders the pixels through the entries and closes them through the view."""
        runner = preview if preview is not None else PreviewScene()
        return runner.sampled_from(identity, self.scene, tuple(name for name, _ in self.entries), pixels).bind(
            lambda values: self.view.map(lambda view: view.form(PyOpenColorIO.GetCurrentConfig(), values)).default_value(Ok(values))
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def viewer_texture(scene: bpy.types.Scene) -> Option[gpu.types.GPUTexture]:
    """Binds `scene.viewer_image` directly as a zero-copy GPU texture when available in GUI mode."""
    viewer = scene.viewer_image
    if bpy.app.background or viewer is None or not viewer.has_data:
        return NOTHING
    try:
        return Some(gpu.texture.from_image(viewer))
    except (AttributeError, RuntimeError, ValueError):
        return NOTHING


def lighting_for(kind: RenderKind, requested: PreviewLighting) -> PreviewLighting:
    """Returns field lighting or clay's fixed ambient strength and key light."""
    return msgspec.structs.replace(requested, strength=0.25, key=4.0, aim=(CLAY_AIM.x, CLAY_AIM.y, CLAY_AIM.z)) if kind is RenderKind.GEOMETRY_CLAY else requested


def node_named(tree: bpy.types.NodeTree, name: str) -> Outcome[bpy.types.Node]:
    """Reads one native node, retaining its missing-key cause."""
    return option.of_optional(tree.nodes.get(name)).to_result_with(partial(Fault.of, Reason.ABSENT, tree.nodes, member=name))


def copied_block[T: bpy.types.ID](identity: Identity, block: T, copies: ExitStack) -> Outcome[T]:
    """Copies a block under the preview route ownership for the copies' scope."""
    refused = partial(Fault.of, HostReason.REFUSED, block)

    def built() -> Outcome[T]:
        return catch(block.copy, exception=RuntimeError)().map_error(refused).bind(lambda copied: option.of_optional(copied).to_result_with(refused))

    return Ownership(kind=type(block), key="preview_route", saved=Saved.NEVER, single=False).made(identity, built, scope=Some(copies))


def rendered(identity: Identity, preview: PreviewScene, target: PreviewTarget, size: int, lighting: PreviewLighting, world: Graph) -> Outcome[Readback]:
    """Renders a geometry or field target through routed copies in the preview scene, formed through the scene view."""
    editor = target.editor
    aov = Some(identity.identifier(PreviewScene.value)) if target.valued else NOTHING

    def staged(scene: bpy.types.Scene, **changes: object) -> Staging:
        return msgspec.structs.replace(Staging(source=scene, input=(size, size), world=world, sun=lighting.sun), **changes)

    def swatched() -> Outcome[bpy.types.Material]:
        def graph(source: bpy.types.Node, name: Option[str]) -> Outcome[Graph]:
            own: Members = {member.path: member.read(source) for member in Descriptor.saved(source, lambda prop: not prop.is_readonly and prop.identifier not in bpy.types.Node.bl_rna.properties)}
            coordinates = Expr(kind=bpy.types.ShaderNodeTexCoord, socket="Generated", socket_type=bpy.types.NodeSocketVector, key=Some("coordinates"))
            inputs = tuple(
                (item.identifier, coordinates if item.type == "VECTOR" else found.read(item))
                for item in source.inputs
                if not item.is_linked
                for found in Descriptor.resolve(item, ("default_value",), bpy.types.Property).to_option().to_list()
            )
            field = Expr(kind=type(source), inputs=inputs, members=own, socket=target.socket, key=Some("field"))
            emission = Expr(kind=bpy.types.ShaderNodeEmission, inputs=(("Color", field),), socket="Emission", key=Some("emission"))
            roots = (
                Expr(kind=bpy.types.ShaderNodeOutputMaterial, inputs=(("Surface", emission),), members={"target": "ALL"}, key=Some("output")),
                *(Expr(kind=bpy.types.ShaderNodeOutputAOV, inputs=(("Value", field),), members={"aov_name": held}, key=Some("aov")) for held in name.to_list()),
            )
            return expressions.lowered(bpy.types.ShaderNodeTree, *roots)

        found: Outcome[bpy.types.Node] = (
            editor.held().bind(lambda root: editor.tree(root).to_result_with(partial(Fault.of, Reason.ABSENT, editor, member=target.node))).bind(lambda tree: node_named(tree, target.node))
        )
        material = SWATCH.created(identity, bpy.data.materials.new, "Swatch")
        return joined(lambda node, mat: joined(lambda graphed, tree: reconciled(graphed, tree, identity), graph(node, aov), tree_of(mat)).map(lambda _: mat), found, material)

    def routed[H: Holder](holder: H, copies: ExitStack) -> Outcome[tuple[H, bpy.types.NodeSocket]]:
        def exposed(inner: bpy.types.NodeTree, source: bpy.types.NodeSocket) -> Outcome[str]:
            return (
                active_output(inner)
                .bind(lambda output: socket_at(output.inputs, "__extend__"))
                .bind(lambda extend: linked_sockets(inner, source, extend, handle_dynamic_sockets=True))
                .map(lambda link: endpoints(link)[3].identifier)
            )

        def entered(node: bpy.types.Node) -> Outcome[bpy.types.NodeTree]:
            group = group_tree(node).to_result_with(partial(Fault.of, Reason.ABSENT, node, member=bpy.types.NodeTree))
            return group.bind(lambda inner: copied_block(identity, inner, copies)).bind(lambda inner: written(node, ("node_tree",), inner).map(lambda _: inner))

        def outward(tree: bpy.types.NodeTree) -> Outcome[bpy.types.NodeSocket]:
            return reduce(
                lambda held, name: held.bind(lambda state: node_named(state[0], name).bind(lambda node: entered(node).map(lambda inner: (inner, ((node, inner), *state[1]))))),
                target.editor.groups,
                Ok((tree, ())),
            ).bind(
                lambda state: reduce(
                    lambda source, parent: source.bind(lambda socket: exposed(parent[1], socket).bind(lambda identifier: socket_at(parent[0].outputs, identifier))),
                    state[1],
                    node_named(state[0], target.node).bind(lambda node: socket_at(node.outputs, target.socket)),
                )
            )

        return copied_block(identity, holder, copies).bind(lambda copy: tree_of(copy).bind(outward).map(lambda socket: (copy, socket)))

    def clayed(copies: ExitStack) -> Outcome[bpy.types.Object]:
        def material_set(group: bpy.types.NodeTree, upstream: bpy.types.NodeSocket, material: bpy.types.Material) -> Outcome[None]:
            def connected(output: bpy.types.NodeGroupOutput, node: bpy.types.Node) -> Outcome[None]:
                return accumulated((
                    socket_at(node.inputs, "Geometry").bind(lambda socket: linked_sockets(group, upstream, socket)),
                    socket_at(node.outputs, "Geometry").bind(lambda socket: linked_sockets(group, socket, output.inputs[0])),
                    socket_at(node.inputs, "Material").bind(lambda socket: written(socket, ("default_value",), material)),
                )).map(lambda _: None)

            return joined(connected, active_output(group), created(group, bpy.types.GeometryNodeSetMaterial))

        def prepared(source: bpy.types.Object, held: tuple[Holder, bpy.types.NodeSocket], material: bpy.types.Material) -> Outcome[bpy.types.Object]:
            holder, socket = held
            return joined(
                lambda group, copied: accumulated((
                    written(copied, ("hide_render",), value=False),
                    written(copied, ("hide_viewport",), value=False),
                    written(modifier := copied.modifiers[editor.modifier], ("node_group",), group),
                    written(modifier, ("show_viewport",), value=True),
                    written(modifier, ("show_render",), value=True),
                    *(
                        written(later, (member,), value=False)
                        for later in itertools.dropwhile(lambda modifier: modifier.name != editor.modifier, copied.modifiers)
                        if later.name != editor.modifier
                        for member in ("show_viewport", "show_render")
                    ),
                    material_set(group, socket, material),
                )).map(lambda _: copied),
                tree_of(holder),
                copied_block(identity, source, copies),
            )

        clay = CLAY.created(identity, bpy.data.materials.new, "Clay").bind(lambda mat: shaded(mat, Clay(), identity))
        return joined(prepared, editor.item.resolve(), editor.held().bind(lambda group: routed(group, copies)), clay)

    def sourced(scene: bpy.types.Scene) -> Outcome[Readback]:
        with intermediate(identity, scene), ExitStack() as copies:
            match target.kind:
                case RenderKind.GEOMETRY_CLAY:
                    staging = clayed(copies).map(lambda subject: staged(scene, viewpoint=subject))
                case RenderKind.FIELD_SWATCH:
                    staging = swatched().map(lambda material: staged(scene, material=Some(material), surface=Some(lighting.surface), value=target.valued))
            return staging.bind(lambda desired: preview.rendered(identity, desired)).bind(lambda readback: readback.formed(viewed(scene), PyOpenColorIO.GetCurrentConfig()))

    return editor.scene.resolve().bind(sourced)


def released_step(identity: Identity, step: Callable[[], Outcome[object]]) -> None:
    """Runs one release step, logging its faults."""
    identity.telemetry.faulted(step())


def unlinked_captures(paths: Mapping[CaptureItem, Path]) -> Outcome[None]:
    """Deletes capture files a fallback render writes, absent ones included."""
    return accumulated(catch(path.unlink, exception=OSError)(missing_ok=True).map_error(partial(Fault.of, Reason.UNWRITABLE, path)) for path in paths.values()).map(lambda _: None)


# --- [COMPOSITION] ----------------------------------------------------------------------

NODE_PREVIEWS: Final = Preference(key="node_previews", form=NodePreviews)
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

__all__ = [
    "NODE_PREVIEWS",
    "SURFACES",
    "Ambient",
    "CameraPose",
    "NodePreviews",
    "PreviewLighting",
    "PreviewMesh",
    "PreviewRuntime",
    "PreviewScene",
    "PreviewStack",
    "Readback",
    "Restoring",
    "RoutedEntry",
    "Sampling",
    "Staging",
    "Studio",
    "White",
    "lighting_for",
    "rendered",
    "viewer_texture",
]
