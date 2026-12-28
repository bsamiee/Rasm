"""Private copies of a compositor and the prefix of it that runs first, and the picture that enters an effect."""

from collections.abc import Generator, Mapping
from contextlib import contextmanager, ExitStack
from functools import partial, reduce
import itertools
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import Self, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Ok, option, try_downcast
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import OpenImageIO
import PyOpenColorIO

from rasm.compositing.effects.declaration import CompositorEffect, Entry, needs_preparation, StagedEffect
from rasm.compositing.effects.entries import PlacedEffect, staged
from rasm.compositing.effects.graphs import CameraFrame
from rasm.compositing.operations.coordinates import dimensions, FrameSpace
from rasm.compositing.stacks.layers import StackLayer
from rasm.compositing.stacks.store import PlacedStack
from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.ids.ownership import Persistence
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.nodes.expressions.values import combine_color, Expr, vector_math
from rasm.nodes.groups.definitions import group_input, NodeGroup
from rasm.nodes.groups.graphs import INPUTS
from rasm.nodes.interfaces.panels import Interface
from rasm.nodes.trees.editing import group_tree, new_node, set_group_tree
from rasm.nodes.trees.keys import KeyedTree, runtime_properties
from rasm.nodes.trees.links import endpoints, links_of, nested, new_link, socket_at
from rasm.rasters.color.processors import color_space
from rasm.rasters.color.viewing import captured_scene_source, converted_image
from rasm.rasters.files.buffers import pixels
from rasm.rasters.files.images import ImageFile
from rasm.rasters.frames import Rectangle
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason, typed
from rasm.records.fields import Identifier
from rasm.records.transactions import remove_on_exit, unwrap
from rasm.render.capture.color_origins import entering_space
from rasm.render.capture.slots import private_slot
from rasm.render.compositor_effects import COLOR_INPUT, COLOR_RESULT
from rasm.render.execution.render import private, rendered_scenes
from rasm.render.files.nodes import FileItem, FileItems
from rasm.render.formats import OutputFormat

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums


# --- [TYPES] ----------------------------------------------------------------------------

type Owner = bpy.types.SceneCompositorEffect | bpy.types.CompositorNodeGroup


class Preparation(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """An effect to prepare with the values it has, by the scene effect that runs it and the group nodes that lead to it in a layer stack."""

    entry: bpy.types.SceneCompositorEffect
    effect: CompositorEffect
    record: Entry
    nodes: tuple[bpy.types.CompositorNodeGroup, ...] = ()


class Authored(msgspec.Struct, frozen=True, kw_only=True):
    """Compositor entry with its group and input snapshot, the state each frame and scope exit assign."""

    entry: bpy.types.SceneCompositorEffect
    group: bpy.types.NodeTree | None
    inputs: Snapshot

    @classmethod
    def of(cls, entry: bpy.types.SceneCompositorEffect) -> Outcome[Self]:
        """Reads an entry's group and inputs."""
        return runtime_properties(entry, "inputs").bind(Snapshot.capture).map(lambda inputs: cls(entry=entry, group=entry.node_group, inputs=inputs))

    def assigned(self) -> Outcome[None]:
        """Points the entry at the group, then applies the input snapshot."""
        return write(self.entry, {"node_group": self.group}).bind(lambda _: runtime_properties(self.entry, "inputs")).bind(lambda found: self.inputs.apply(found).outcome)


class StagedScene:
    """Owns one scene and its render dependencies during compositor staging."""

    __slots__ = ("config", "namespace", "scene", "scope", "sources")

    def __init__(self, scene: bpy.types.Scene, namespace: str) -> None:
        """Track the authored scene and its temporary compositor groups."""
        self.scene, self.namespace = scene, namespace
        self.config = PyOpenColorIO.GetCurrentConfig()
        self.scope = ExitStack()
        self.sources = rendered_scenes(scene)

    def isolated(self, scope: ExitStack) -> Outcome[None]:
        """Copies render-enabled graphs, suppresses authored File Output and Viewer nodes, and keeps what the scenes show and hold."""
        entries = tuple(
            (entry, tree) for source in self.sources for entry in source.compositor_effects if entry.enable_for_render and isinstance(tree := entry.node_group, bpy.types.CompositorNodeTree)
        )

        def locked(scene: bpy.types.Scene) -> None:
            SceneFrame.preserve(scope, scene)
            unwrap(write(scene.render, {"use_render_cache": False, "use_lock_interface": True}, scope=scope))

        def applied(pairs: tuple[tuple[bpy.types.NodeTree, bpy.types.CompositorNodeTree], ...]) -> Outcome[None]:
            copies = dict(pairs)

            def swapped(authored: Authored, group: bpy.types.CompositorNodeTree) -> Outcome[None]:
                scope.callback(lambda: unwrap(authored.assigned()))
                return msgspec.structs.replace(authored, group=group).assigned()

            return (
                accumulated(
                    write(live, {"mute": True}).map(lambda _: None)
                    if isinstance(live, bpy.types.CompositorNodeOutputFile | bpy.types.CompositorNodeViewer)
                    else group_tree(live).bind(lambda child: option.of_optional(copies.get(child))).map(lambda copy: set_group_tree(live, copy)).default_value(Ok(None))
                    for tree in copies.values()
                    for live in tree.nodes
                )
                .bind(lambda _: accumulated(Authored.of(entry).bind(lambda authored: swapped(authored, copies[tree])) for entry, tree in entries))
                .map(lambda _: None)
            )

        scope.enter_context(staged(*self.sources))
        scope.enter_context(private(*self.sources))
        seq.iter(locked)(self.sources)
        return private_slot(scope, self.scene).bind(lambda _: accumulated(copied_group(scope, tree).map(lambda clone: (tree, clone)) for tree in nested(tree for _, tree in entries))).bind(applied)

    @staticmethod
    def output(name: str, raster: Expr, directory: Path, frame: CameraFrame, linear: PyOpenColorIO.ColorSpace, data: PyOpenColorIO.ColorSpace) -> tuple[Expr, ...]:
        """Captures realized input pixels in the linear space and native coordinate bounds as data in the same multiview render."""
        realized = Expr(kind=bpy.types.CompositorNodeBlur, inputs=(("Image", raster),), socket="Image", socket_type=bpy.types.NodeSocketColor)
        location = dimensions(realized).at("Location", bpy.types.NodeSocketVector)
        neutral = Expr(kind=bpy.types.CompositorNodeTranslate, inputs=(("Image", realized), ("X", -location["X"]), ("Y", -location["Y"])), socket="Image", socket_type=bpy.types.NodeSocketColor)
        space = FrameSpace.of(realized, frame.aspect, frame.scale)
        pitch = vector_math("DIVIDE", (1.0, 1.0, 0.0), space.scale)
        minimum, maximum = (
            tuple(Expr(kind=bpy.types.CompositorNodeLevels, inputs=(("Image", space.point), ("Channel", channel)), socket=socket) for channel in ("Red", "Green")) for socket in ("Minimum", "Maximum")
        )
        terms: Mapping[Identifier, Expr] = {
            "carrier": Expr(kind=bpy.types.CompositorNodeBlankImage, inputs=(("Size", (2, 1)),), socket="Image", socket_type=bpy.types.NodeSocketColor),
            "bounds": combine_color(
                minimum[0] + (location["X"] - 0.5) * pitch["X"],
                minimum[1] + (location["Y"] - 0.5) * pitch["Y"],
                maximum[0] + (location["X"] + 0.5) * pitch["X"],
                maximum[1] + (location["Y"] + 0.5) * pitch["Y"],
            ),
        }
        return (
            Expr(
                kind=bpy.types.CompositorNodeOutputFile,
                inputs=(("image", neutral),),
                members=OutputFormat.lossless(linear.getName()).file_output(directory),
                content=FileItems(items={"image": FileItem(name=name, socket_type="RGBA")}),
            ).keyed("capture_file"),
            Expr(
                kind=bpy.types.CompositorNodeOutputFile,
                inputs=tuple(terms.items()),
                members=OutputFormat.lossless(data.getName(), layered=True).file_output(directory, f"{name}_geometry"),
                content=FileItems(items={key: FileItem(name=key, socket_type="RGBA") for key in terms}),
            ).keyed("capture_file_geometry"),
        )

    def resolved(self, entry: bpy.types.SceneCompositorEffect, path: tuple[bpy.types.CompositorNodeGroup, ...], *, scope: ExitStack | None = None) -> Outcome[tuple[Owner, bpy.types.NodeTree]]:
        """Returns what the last step of a path runs its group with, and the group. A scope gets a copy of each group on the way, free to change."""

        def reached(owner: Owner, tree: bpy.types.NodeTree) -> Outcome[tuple[Owner, bpy.types.NodeTree]]:
            return Ok((owner, tree)) if scope is None else copied_group(scope, tree).bind(lambda copy: repointed(owner, copy).map(lambda _: (owner, copy)))

        def step(found: tuple[Owner, bpy.types.NodeTree], original: bpy.types.CompositorNodeGroup) -> Outcome[tuple[Owner, bpy.types.NodeTree]]:
            tree = found[1]
            node = option.of_optional(try_downcast(bpy.types.CompositorNodeGroup, tree.nodes.get(original.name))).to_result_with(partial(Fault.of, Reason.ABSENT, tree, member=original.name))
            return node.bind(lambda held: group_tree(held).to_result_with(partial(Fault.of, Reason.ABSENT, held, member="node_tree")).bind(partial(reached, held)))

        return reduce(lambda done, original: done.bind(partial(step, original=original)), path, KeyedTree.used_by(entry, self.namespace).bind(lambda keys: reached(entry, keys.tree)))

    @contextmanager
    def held(self) -> Generator[ExitStack]:
        """Retains execution flags and temporary native data across all contributing scenes."""
        with self.scope as scope:
            scope.enter_context(staged(*self.sources))
            for scene in self.sources:
                unwrap(write(scene.render, {"use_lock_interface": True}, scope=scope))
            yield scope

    def prefix(self, target: Preparation, path: Path, camera: CameraFrame, /) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
        """Render the passes needed to prepare the next compositor stage."""
        entry = target.entry
        with ExitStack() as scope, bpy.context.temp_override(scene=self.scene):
            entries = tuple(self.scene.compositor_effects)
            for later in entries[entries.index(entry) + 1 :]:
                unwrap(write(later, {"enable_for_render": False}, scope=scope))
            return (
                self
                .isolated(scope)
                .bind(lambda _: self.resolved(entry, target.nodes, scope=scope))
                .bind(lambda found: self.capture_link(scope, found[1], path, camera))
                .bind(lambda _: call_operator(bpy.ops.render.render, {}))
            )

    def capture_link(self, scope: ExitStack, tree: bpy.types.NodeTree, path: Path, camera: CameraFrame, /) -> Outcome[None]:
        """Inserts the capture into existing links while preserving native multi-input ordering."""
        raster = group_input(COLOR_INPUT.key, bpy.types.NodeSocketColor)
        group = (
            combined(color_space(self.config, PyOpenColorIO.ROLE_SCENE_LINEAR), color_space(self.config, PyOpenColorIO.ROLE_DATA))
            .map(partial(self.output, path.stem, raster, path.parent, camera))
            .bind(lambda roots: NodeGroup.of("stage_capture", Interface(inputs=(COLOR_INPUT,), outputs=(COLOR_RESULT,)), {COLOR_RESULT.key: raster.keeping(*roots)}, bpy.types.CompositorNodeTree))
        )

        def connect(source: bpy.types.NodeSocket, capture: bpy.types.NodeTree) -> Outcome[None]:
            keys = KeyedTree.of(capture, self.namespace).sockets
            links = links_of(source)

            def wired(node: bpy.types.CompositorNodeGroup) -> Outcome[None]:
                def insert(inlet: bpy.types.NodeSocket, outlet: bpy.types.NodeSocket) -> Outcome[None]:
                    return new_link(tree, source, inlet).bind(lambda _: accumulated(relinked(tree, outlet, link) for link in links)).map(lambda _: None)

                return set_group_tree(node, capture).bind(
                    lambda _: combined(socket_at(node.inputs, COLOR_INPUT.key, keys.inputs), socket_at(node.outputs, COLOR_RESULT.key, keys.outputs)).bind(insert)
                )

            return new_node(tree, bpy.types.CompositorNodeGroup).bind(wired)

        return combined(
            KeyedTree.of(tree, self.namespace).socket(INPUTS, COLOR_INPUT.key, output=True),
            remove_on_exit(
                scope, bpy.data.node_groups.remove, group.map(lambda held: msgspec.structs.replace(held, single=False, saved=Persistence.RUNTIME)).bind(lambda held: held.install(self.namespace))
            ),
        ).bind(connect)


# --- [OPERATIONS] -----------------------------------------------------------------------


def repointed(owner: Owner, group: bpy.types.NodeTree, /) -> Outcome[None]:
    match owner:
        case bpy.types.SceneCompositorEffect():
            return Authored.of(owner).bind(lambda before: msgspec.structs.replace(before, group=group).assigned())
        case bpy.types.CompositorNodeGroup():
            return set_group_tree(owner, group)


def relinked(tree: bpy.types.NodeTree, outlet: bpy.types.NodeSocket, link: bpy.types.NodeLink, /) -> Outcome[None]:
    _, _, _, inlet = endpoints(link)

    def replace(replacement: bpy.types.NodeLink) -> None:
        if inlet.is_multi_input:
            replacement.swap_multi_input_sort_id(link)
        tree.links.remove(link)

    return new_link(tree, outlet, inlet, verify_limits=False).map(replace)


def copied_group[T: bpy.types.NodeTree](scope: ExitStack, tree: T) -> Outcome[T]:
    """Keeps a native node tree copy alive through the caller's scope."""
    copy = tree.copy
    failed = partial(Fault.of, Reason.FAILED, copy)
    return remove_on_exit(scope, bpy.data.node_groups.remove, catch(copy, exception=RuntimeError)().map_error(failed).bind(lambda clone: option.of_optional(clone).to_result_with(failed)))


# --- [TARGETS]


def stack_stages[O: bpy.types.SceneCompositorEffect | bpy.types.CompositorNodeGroup](
    stack: PlacedStack[O], entry: bpy.types.SceneCompositorEffect, evaluated: bpy.types.Scene | None, /
) -> Outcome[tuple[Preparation, ...]]:
    """Returns the effects of every layer to prepare, those of a nested stack first: what runs in an evaluated copy of the scene, or without one all that could at some frame."""

    def targets(tree: bpy.types.NodeTree, nested: tuple[PlacedStack[bpy.types.CompositorNodeGroup], ...], layer: StackLayer) -> Outcome[tuple[Preparation, ...]]:
        nodes = KeyedTree.of(tree, stack.namespace).nodes

        def led(node: bpy.types.CompositorNodeGroup, found: tuple[Preparation, ...]) -> Outcome[tuple[Preparation, ...]]:
            return settable(node, stack.namespace).map(lambda _: tuple(msgspec.structs.replace(row, nodes=(node, *row.nodes)) for row in found)) if found else Ok(())

        def own(held: Entry) -> Outcome[tuple[Preparation, ...]]:
            node = nodes.get(held.key)
            running = evaluated is None or (layer.use_effects and bool(held.enables) and needs_preparation(held.record))
            if not running or not isinstance(held.record, StagedEffect) or not isinstance(node, bpy.types.CompositorNodeGroup):
                return Ok(())
            return stack.catalog.find(type(held.record)).bind(lambda effect: led(node, (Preparation(entry=entry, effect=effect, record=held),)))

        shown = (stack_stages(held, entry, evaluated).bind(partial(led, held.owner)) for held in nested if held.owner == nodes.get(layer.node))
        return accumulated((*shown, *map(own, layer.effects))).map(lambda found: tuple(itertools.chain.from_iterable(found))) if layer.visible else Ok(())

    return combined(stack.group, stack.nested(), stack.structure() if evaluated is None else stack.at(evaluated).read()).bind(
        lambda tree, nested, held: accumulated(targets(tree, nested, layer) for layer in held.layers).map(lambda found: tuple(itertools.chain.from_iterable(found)))
    )


def settable(node: bpy.types.CompositorNodeGroup, namespace: str, /) -> Outcome[None]:
    """Refuses a group node whose settings an artist linked to other nodes, as only the compositor knows what those give."""

    def checked(tree: bpy.types.NodeTree, keys: KeyedTree) -> Outcome[None]:
        links = ((source, inlet) for link in tree.links for source, _, target, inlet in (endpoints(link),) if target == node and not isinstance(source, bpy.types.NodeGroupInput))
        source = next((source for source, inlet in links if inlet.identifier != keys.native(COLOR_INPUT.key)), None)
        return Ok(None) if source is None else Error(Fault.of(Reason.OUTSIDE, node, source, member="settings with values of their own"))

    return combined(typed(bpy.types.NodeTree, node, node.id_data), KeyedTree.used_by(node, namespace)).bind(checked)


def evaluated_scene(scene: bpy.types.Scene, /) -> bpy.types.Scene:
    """Returns the evaluated copy of a scene at its frame."""
    with bpy.context.temp_override(scene=scene):
        return scene.evaluated_get(bpy.context.evaluated_depsgraph_get())


# --- [CAPTURE]


def entering_picture(placed: PlacedEffect, /, *, region: Rectangle | None = None, native: bool = False) -> Outcome[ImageFile]:
    """Renders the picture that enters an effect a scene runs itself, after the effects the viewport shows before it, and leaves the scene as it was.

    Returns:
        The picture in the working space, or as it is encoded when `native`, and only what lies inside the region when one is given.
    """
    config = PyOpenColorIO.GetCurrentConfig()

    def encoding(entry: bpy.types.SceneCompositorEffect) -> Outcome[str]:
        found = KeyedTree.used_by(entry, placed.namespace).bind(lambda keys: keys.socket(INPUTS, COLOR_INPUT.key, output=True))
        return found.bind(lambda source: entering_space(config, entry, source.identifier).to_result_with(partial(Fault.of, Reason.ABSENT, entry, member="encoding colorspace")))

    def read(entry: bpy.types.SceneCompositorEffect, space: str) -> Outcome[ImageFile]:
        source = Ok(NOTHING) if native else captured_scene_source(config, space)
        return combined(source, _captured(placed.scene, entry, space, placed.namespace)).bind(
            lambda light, file: converted_image(
                config, bpy.data.colorspace.working_space, file if region is None else msgspec.structs.replace(file, pixels=file.pixels[region.window(*file.pixels.shape[:2])]), source=light
            )
        )

    return typed(bpy.types.SceneCompositorEffect, placed.scene, placed.owner).bind(lambda entry: encoding(entry).bind(partial(read, entry)))


def _captured(scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, space: str, namespace: str, /) -> Outcome[ImageFile]:
    with ExitStack() as selected, TemporaryDirectory(dir=bpy.app.tempdir) as directory, bpy.context.temp_override(scene=scene):
        entries = tuple(scene.compositor_effects)
        selected_at = entries.index(entry)
        for index, item in enumerate(entries):
            unwrap(write(item, {"enable_for_render": item.enable_for_preview if index < selected_at else item == entry}, scope=selected))
        staging = StagedScene(scene, namespace)
        path = Path(directory, "entering.exr")

        def captured_tree(tree: bpy.types.NodeTree, linear: PyOpenColorIO.ColorSpace) -> Outcome[None]:
            def output(tree: bpy.types.NodeTree, socket: bpy.types.NodeSocket, target: bpy.types.Node) -> Outcome[None]:
                return (
                    FileItems(items={path.stem: FileItem(name=path.stem, socket_type="RGBA")})
                    .apply(target, namespace, None, selected)
                    .bind(lambda _: write(target, OutputFormat.lossless(linear.getName()).file_output(path.parent)))
                    .bind(lambda _: socket_at(target.inputs, 0))
                    .bind(lambda inlet: new_link(tree, socket, inlet))
                    .map(lambda _: None)
                )

            return (
                KeyedTree.of(tree, namespace).socket(INPUTS, COLOR_INPUT.key, output=True).bind(lambda socket: new_node(tree, bpy.types.CompositorNodeOutputFile).bind(partial(output, tree, socket)))
            )

        def read(_: object) -> Outcome[ImageFile]:
            image = OpenImageIO.ImageBuf(str(path))
            return pixels(image).map(lambda values: ImageFile(pixels=values, colorspace=space, header=image.spec()))

        return (
            color_space(staging.config, PyOpenColorIO.ROLE_SCENE_LINEAR)
            .bind(lambda linear: staging.isolated(selected).bind(lambda _: staging.resolved(entry, (), scope=selected)).bind(lambda found: captured_tree(found[1], linear)))
            .bind(lambda _: call_operator(bpy.ops.render.render, {}))
            .bind(read)
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["entering_picture"]
