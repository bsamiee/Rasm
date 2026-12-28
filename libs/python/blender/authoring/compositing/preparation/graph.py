"""Private copies of a compositor and the prefix of it that runs first, and the picture that enters an effect."""

from collections.abc import Generator, Mapping
from contextlib import contextmanager, ExitStack
from functools import cache, partial, reduce
import itertools
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import Self, TYPE_CHECKING

import bpy
from expression import Error, Ok, option, Some, try_downcast
from expression.collections import seq
from expression.extra.result import catch
import msgspec
import OpenImageIO
import PyOpenColorIO

from rasm.compositing.effects.declaration import CompositorEffect, Entry, needs_preparation, StagedEffect
from rasm.compositing.effects.entries import staged
from rasm.compositing.effects.graphs import CameraFrame
from rasm.compositing.operations.coordinates import dimensions, FrameSpace
from rasm.compositing.stacks.layers import effects_key, StackLayer
from rasm.compositing.stacks.store import PlacedStack
from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.ids.ownership import Persistence
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.datablocks.snapshots.records import Snapshot
from rasm.nodes.expressions.values import combine_color, Expr, vector_math
from rasm.nodes.groups.definitions import group_input, NodeGroup
from rasm.nodes.groups.graphs import INPUTS
from rasm.nodes.interfaces.panels import Interface
from rasm.nodes.settings.contents import EditorSettings
from rasm.nodes.trees.editing import group_tree, new_node, set_group_tree
from rasm.nodes.trees.keys import KeyedTree, runtime_properties
from rasm.nodes.trees.links import endpoints, links_of, new_link, socket_at
from rasm.nodes.trees.traversal import nested
from rasm.rasters.color.processors import color_space
from rasm.rasters.files.buffers import pixels
from rasm.rasters.files.images import ImageFile
from rasm.records.faults import accumulated, combined, converted_value, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.transactions import remove_on_exit, unwrap
from rasm.render.capture.slots import private_slot
from rasm.render.compositor_effects import COLOR_INPUT, COLOR_RESULT
from rasm.render.execution.render import private, rendered_scenes
from rasm.render.files.nodes import FileItem, FileItems
from rasm.render.formats import OutputFormat

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums


# --- [TYPES] ----------------------------------------------------------------------------

type GroupPath = tuple[bpy.types.CompositorNodeGroup, ...]
type StageTarget = tuple[GroupPath, CompositorEffect, Entry, Mapping[GroupPath, tuple[Identifier, ...]]]
type Owner = bpy.types.SceneCompositorEffect | bpy.types.CompositorNodeGroup
type Preparation = tuple[bpy.types.SceneCompositorEffect, StageTarget]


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
                content=Some(FileItems(items={"image": FileItem(name=name, socket_type="RGBA")})),
            ).keyed("capture_file"),
            Expr(
                kind=bpy.types.CompositorNodeOutputFile,
                inputs=tuple(terms.items()),
                members=OutputFormat.lossless(data.getName(), layered=True).file_output(directory, f"{name}_geometry"),
                content=Some(FileItems(items={key: FileItem(name=key, socket_type="RGBA") for key in terms})),
            ).keyed("capture_file_geometry"),
        )

    def resolved(
        self, entry: bpy.types.SceneCompositorEffect, path: tuple[bpy.types.CompositorNodeGroup, ...], *, scope: ExitStack | None = None
    ) -> Outcome[tuple[tuple[Owner, ...], bpy.types.NodeTree]]:
        """Resolves an instance path, optionally copying each group on that path for mutation."""

        def reached_tree(owners: tuple[Owner, ...], tree: bpy.types.NodeTree) -> Outcome[tuple[tuple[Owner, ...], bpy.types.NodeTree]]:
            return Ok((owners, tree)) if scope is None else copied_group(scope, tree).bind(lambda copy: repointed(owners[-1], copy).map(lambda _: (owners, copy)))

        def step(done: Outcome[tuple[tuple[Owner, ...], bpy.types.NodeTree]], original: bpy.types.CompositorNodeGroup) -> Outcome[tuple[tuple[Owner, ...], bpy.types.NodeTree]]:
            def entered(found: tuple[tuple[Owner, ...], bpy.types.NodeTree]) -> Outcome[tuple[tuple[Owner, ...], bpy.types.NodeTree]]:
                owners, tree = found
                return (
                    option
                    .of_optional(try_downcast(bpy.types.CompositorNodeGroup, tree.nodes.get(original.name)))
                    .to_result_with(partial(Fault.of, Reason.ABSENT, tree, member=original.name))
                    .bind(lambda node: group_tree(node).to_result_with(partial(Fault.of, Reason.ABSENT, node, member="node_tree")).bind(partial(reached_tree, (*owners, node))))
                )

            return done.bind(entered)

        return reduce(step, path, KeyedTree.used_by(entry, self.namespace).bind(lambda keys: reached_tree((entry,), keys.tree)))

    def active(self, staged: tuple[Preparation, ...]) -> Outcome[tuple[Preparation, ...]]:
        """Selects the targets whose parent execution controls and preparation gate hold in evaluated native inputs."""

        @cache
        def evaluated() -> bpy.types.Scene:
            with bpy.context.temp_override(scene=self.scene):
                return self.scene.evaluated_get(bpy.context.evaluated_depsgraph_get())

        def enabled(target: Preparation) -> Outcome[bool]:
            entry, (path, effect, record, gates) = target

            def at(owner: tuple[bpy.types.CompositorNodeGroup, ...]) -> Outcome[Mapping[Identifier, Value | EditorSettings]]:
                return self.resolved(entry, owner).bind(lambda found: self.values(found[0], evaluated().compositor_effects[entry.name], found[1]))

            outcomes = (at(owner).bind(lambda values: accumulated(converted_value(bool, key, values.get(key, True)) for key in keys).map(all)) for owner, keys in gates.items())
            return option.of_optional(next((held for held in outcomes if held != Ok(True)), None)).default_with(
                lambda: at(path).bind(lambda values: effect.filled(record, values)).map(lambda held: needs_preparation(held.record))
            )

        return accumulated(enabled(target) for target in staged).map(lambda enabled: tuple(target for target, held in zip(staged, enabled, strict=True) if held))

    def values(self, owners: tuple[Owner, ...], reading: bpy.types.SceneCompositorEffect, tree: bpy.types.NodeTree) -> Outcome[Mapping[Identifier, Value | EditorSettings]]:
        """Reads target sockets through their native group-input ancestry to evaluated entry values."""
        target = owners[-1]

        def default(socket: bpy.types.NodeSocket) -> Outcome[Value]:
            return Descriptor.resolve(socket, "default_value", bpy.types.Property).map(lambda descriptor: descriptor.read(socket))

        def followed(socket: bpy.types.NodeSocket | Outcome[Value], owner: Owner) -> bpy.types.NodeSocket | Outcome[Value]:
            match socket:
                case bpy.types.NodeSocket() if links := links_of(socket):
                    match endpoints(links[0]):
                        case bpy.types.NodeGroupInput(), outlet, _, _:
                            return (
                                runtime_properties(reading, f"inputs.{outlet.identifier}").bind(
                                    lambda held: Descriptor.resolve(held, "value", bpy.types.Property).map(lambda descriptor: descriptor.read(held))
                                )
                                if isinstance(owner, bpy.types.SceneCompositorEffect)
                                else owner.inputs[outlet.identifier]
                            )
                        case source, _, _, _:
                            return Error(Fault.of(Reason.OUTSIDE, source.name, member="CPU scalar input"))
                case bpy.types.NodeSocket():
                    return default(socket)
                case _:
                    return socket

        def read(socket: bpy.types.NodeSocket) -> Outcome[Value]:
            held = reduce(followed, reversed(owners[:-1]), socket)
            return default(held) if isinstance(held, bpy.types.NodeSocket) else held

        match target:
            case bpy.types.SceneCompositorEffect():
                keys = KeyedTree.of(tree, self.namespace)
                shown = tuple(key for key in keys.sockets.inputs if key != COLOR_INPUT.key)
                return accumulated(keys.value(reading, key).map(lambda held, key=key: (key, held)) for key in shown).map(dict[Identifier, Value | EditorSettings])
            case bpy.types.CompositorNodeGroup():
                sockets = {socket.identifier: socket for socket in target.inputs}
                return accumulated(
                    read(socket).map(lambda val: (key, val))
                    for key, identifier in KeyedTree.of(tree, self.namespace).sockets.inputs.items()
                    if key != COLOR_INPUT.key and (socket := sockets.get(identifier)) is not None
                ).map(dict[Identifier, Value | EditorSettings])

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
        entry, (nodes, _, _, _) = target
        with ExitStack() as scope, bpy.context.temp_override(scene=self.scene):
            entries = tuple(self.scene.compositor_effects)
            for later in entries[entries.index(entry) + 1 :]:
                unwrap(write(later, {"enable_for_render": False}, scope=scope))
            return (
                self
                .isolated(scope)
                .bind(lambda _: self.resolved(entry, nodes, scope=scope))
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


def stack_stages[O: bpy.types.SceneCompositorEffect | bpy.types.CompositorNodeGroup](stack: PlacedStack[O], /) -> Outcome[tuple[StageTarget, ...]]:
    """Returns the staged effects of every layer, those of a nested stack first.

    Each comes with the group nodes that lead to it, its structure, and the checkboxes that have to be on for it to run, by the group they belong to.
    """

    def targets(tree: bpy.types.NodeTree, nested: tuple[PlacedStack[bpy.types.CompositorNodeGroup], ...], layer: StackLayer) -> Outcome[tuple[StageTarget, ...]]:
        nodes = KeyedTree.of(tree, stack.namespace).nodes
        source = nodes.get(layer.node)

        def inside(held: PlacedStack[bpy.types.CompositorNodeGroup]) -> Outcome[tuple[StageTarget, ...]]:
            node = held.owner
            if node != source:
                return Ok(())
            return stack_stages(held).map(
                lambda found: tuple(((node, *path), effect, entry, {(): (layer.key,)} | {(node, *owner): keys for owner, keys in gates.items()}) for path, effect, entry, gates in found)
            )

        def own(entry: Entry) -> Outcome[tuple[StageTarget, ...]]:
            node = nodes.get(entry.key)
            if not isinstance(entry.record, StagedEffect) or not isinstance(node, bpy.types.CompositorNodeGroup):
                return Ok(())
            return stack.catalog.find(type(entry.record)).map(lambda effect: (((node,), effect, entry, {(): (layer.key, effects_key(layer), entry.key)}),))

        return accumulated((*map(inside, nested), *map(own, layer.effects))).map(lambda found: tuple(itertools.chain.from_iterable(found)))

    return combined(stack.group, stack.nested(), stack.structure()).bind(
        lambda tree, nested, held: accumulated(targets(tree, nested, layer) for layer in held.layers).map(lambda found: tuple(itertools.chain.from_iterable(found)))
    )


# --- [CAPTURE]


def captured_input(scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, space: str, /, *, namespace: str) -> Outcome[ImageFile]:
    """Renders the entry input of the original group through isolated groups into an owned EXR in its captured encoding."""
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

__all__ = ["Preparation"]
