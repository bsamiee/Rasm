"""Private copies of a compositor and the prefix of it that runs first, and the picture that enters an effect."""

from collections.abc import Generator, Mapping
from contextlib import contextmanager, ExitStack
from functools import partial, reduce
import itertools
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import Self

import bpy
from expression import Error, NOTHING, Ok, try_downcast
from expression.collections import seq
import msgspec
import OpenImageIO
import PyOpenColorIO

from rasm.compositing.effects.declaration import CompositorEffect, Entry, needs_preparation, StagedEffect
from rasm.compositing.effects.entries import PlacedEffect, staged
from rasm.compositing.effects.graphs import CameraFrame, GroupContext
from rasm.compositing.operations.coordinates import dimensions, FrameSpace, PixelGrid, uv_mapped
from rasm.compositing.operations.filters import statistic
from rasm.compositing.stacks.layers import RenderPass, StackLayer
from rasm.compositing.stacks.recombination import Recombined
from rasm.compositing.stacks.store import PlacedStack
from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.ids.blocks import build_id, copy_id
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
from rasm.nodes.trees.links import endpoints, links_of, new_link, socket_at
from rasm.rasters.color.processors import color_space
from rasm.rasters.color.viewing import captured_scene_source, converted_image
from rasm.rasters.files.buffers import pixels
from rasm.rasters.files.images import ImageFile
from rasm.rasters.frames import Rectangle
from rasm.records.faults import accumulated, combined, Fault, Outcome, present, Reason, typed
from rasm.records.fields import Identifier
from rasm.records.transactions import unwrap
from rasm.render.capture.color_origins import entering_space
from rasm.render.capture.slots import private_slot
from rasm.render.compositor_effects import COLOR_INPUT, COLOR_RESULT, render_effects, without_outputs
from rasm.render.execution.render import private_render, rendered_scenes
from rasm.render.files.nodes import FileItem, FileItems
from rasm.render.formats import OutputFormat

# --- [TYPES] ----------------------------------------------------------------------------

type Owner = bpy.types.SceneCompositorEffect | bpy.types.CompositorNodeGroup


class Preparation(msgspec.Struct, frozen=True, kw_only=True, eq=False):
    """An effect to prepare with the values it has, by the scene effect that runs it and the group nodes that lead to it in a layer stack."""

    entry: bpy.types.SceneCompositorEffect
    effect: CompositorEffect
    record: Entry
    layer: StackLayer | None = None
    nodes: tuple[bpy.types.CompositorNodeGroup, ...] = ()

    @property
    def view_layer(self) -> str | None:
        """Layer whose passes the effect reads by default, as in the stack's graph."""
        return self.layer.source.layer if self.layer is not None and isinstance(self.layer.source, RenderPass | Recombined) else None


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
        """Takes what writes a file or publishes a viewer out of the effects the scenes render, and keeps what the scenes show and hold."""
        silent = without_outputs(scope)

        def locked(scene: bpy.types.Scene) -> None:
            SceneFrame.preserve(scope, scene)
            unwrap(write(scene.render, {"use_render_cache": False, "use_lock_interface": True}, scope=scope))

        def swapped(authored: Authored, group: bpy.types.NodeTree) -> Outcome[None]:
            scope.callback(lambda: unwrap(authored.assigned()))
            return msgspec.structs.replace(authored, group=group).assigned()

        scope.enter_context(staged(*self.sources))
        scope.enter_context(private_render(*self.sources))
        seq.iter(locked)(self.sources)
        swaps = (combined(Authored.of(entry), silent(tree)).bind(swapped) for source in self.sources for entry in render_effects(source) if (tree := entry.node_group) is not None)
        return private_slot(scope, self.scene).bind(lambda _: accumulated(swaps)).map(lambda _: None)

    @staticmethod
    def output(name: str, raster: Expr, directory: Path, frame: CameraFrame, pictures: Mapping[Identifier, Expr], linear: PyOpenColorIO.ColorSpace, data: PyOpenColorIO.ColorSpace) -> tuple[Expr, ...]:
        """Captures realized input pixels in the linear space and native coordinate bounds as data in the same multiview render."""
        realized = Expr(kind=bpy.types.CompositorNodeBlur, inputs=(("Image", raster),), socket="Image", socket_type=bpy.types.NodeSocketColor)
        location = dimensions(realized).at("Location", bpy.types.NodeSocketVector)
        neutral = Expr(kind=bpy.types.CompositorNodeTranslate, inputs=(("Image", realized), ("X", -location["X"]), ("Y", -location["Y"])), socket="Image", socket_type=bpy.types.NodeSocketColor)
        space = FrameSpace.of(realized, frame.aspect, frame.scale)
        pitch = vector_math("DIVIDE", (1.0, 1.0, 0.0), space.scale)
        minimum, maximum = (tuple(statistic(space.point, socket, channel=channel) for channel in ("Red", "Green")) for socket in ("Minimum", "Maximum"))
        terms: Mapping[Identifier, Expr] = {
            "carrier": Expr(kind=bpy.types.CompositorNodeBlankImage, inputs=(("Size", (2, 1)),), socket="Image", socket_type=bpy.types.NodeSocketColor),
            "bounds": combine_color(
                minimum[0] + (location["X"] - 0.5) * pitch["X"],
                minimum[1] + (location["Y"] - 0.5) * pitch["Y"],
                maximum[0] + (location["X"] + 0.5) * pitch["X"],
                maximum[1] + (location["Y"] + 0.5) * pitch["Y"],
            ),
        }

        def layers(suffix: str, fields: Mapping[Identifier, Expr]) -> Expr:
            return Expr(
                kind=bpy.types.CompositorNodeOutputFile,
                inputs=tuple(fields.items()),
                members=OutputFormat.lossless(data.getName(), layered=True).file_output(directory, f"{name}_{suffix}"),
                content=FileItems(items={key: FileItem(name=key, socket_type="RGBA") for key in fields}),
            ).keyed(f"capture_file_{suffix}")

        def aligned() -> Expr:
            grid = PixelGrid.of(neutral).base
            return layers("pictures", {key: uv_mapped(value, grid, extension=("Extend", "Extend")) for key, value in pictures.items()})

        return (
            Expr(
                kind=bpy.types.CompositorNodeOutputFile,
                inputs=(("image", neutral),),
                members=OutputFormat.lossless(linear.getName()).file_output(directory),
                content=FileItems(items={"image": FileItem(name=name, socket_type="RGBA")}),
            ).keyed("capture_file"),
            layers("geometry", terms),
            *((aligned(),) if pictures else ()),
        )

    def resolved(self, entry: bpy.types.SceneCompositorEffect, path: tuple[bpy.types.CompositorNodeGroup, ...], *, scope: ExitStack | None = None) -> Outcome[tuple[Owner, bpy.types.NodeTree]]:
        """Returns what the last step of a path runs its group with, and the group. A scope gets a copy of each group on the way, free to change."""

        def reached(owner: Owner, tree: bpy.types.NodeTree) -> Outcome[tuple[Owner, bpy.types.NodeTree]]:
            return Ok((owner, tree)) if scope is None else build_id(copy_id(tree), Ok, scope).bind(lambda copy: repointed(owner, copy).map(lambda _: (owner, copy)))

        def step(found: tuple[Owner, bpy.types.NodeTree], original: bpy.types.CompositorNodeGroup) -> Outcome[tuple[Owner, bpy.types.NodeTree]]:
            tree = found[1]
            node = present(tree, original.name, try_downcast(bpy.types.CompositorNodeGroup, tree.nodes.get(original.name)))
            return node.bind(lambda held: present(held, "node_tree", group_tree(held)).bind(partial(reached, held)))

        return reduce(lambda done, original: done.bind(partial(step, original=original)), path, KeyedTree.used_by(entry, self.namespace).bind(lambda keys: reached(entry, keys.tree)))

    @contextmanager
    def held(self) -> Generator[ExitStack]:
        """Retains execution flags and temporary native data across all contributing scenes."""
        with self.scope as scope:
            scope.enter_context(staged(*self.sources))
            for scene in self.sources:
                unwrap(write(scene.render, {"use_lock_interface": True}, scope=scope))
            yield scope

    def prefix(self, target: Preparation, path: Path, camera: CameraFrame, /) -> Outcome[tuple[Identifier, ...]]:
        """Render the passes needed to prepare the next compositor stage."""
        entry, record = target.entry, target.record.record
        raster = group_input(COLOR_INPUT.key, bpy.types.NodeSocketColor)
        with bpy.context.temp_override(scene=self.scene), ExitStack() as scope:
            entries = tuple(self.scene.compositor_effects)
            for later in entries[entries.index(entry) + 1 :]:
                unwrap(write(later, {"enable_for_render": False}, scope=scope))

            def captured(pictures: Mapping[Identifier, Expr]) -> Outcome[tuple[Identifier, ...]]:
                return (
                    self
                    .isolated(scope)
                    .bind(lambda _: self.resolved(entry, target.nodes, scope=scope))
                    .bind(lambda found: self.capture_link(scope, found[1], path, camera, raster, pictures))
                    .bind(lambda _: call_operator(bpy.ops.render.render, {}))
                    .map(lambda _: tuple(pictures))
                )

            if isinstance(record, StagedEffect) and (capture := record.capture) is not None:
                context = GroupContext(scene=self.scene, namespace=self.namespace, config=self.config, view_layer=target.view_layer)
                return capture(context, raster).bind(captured)
            return captured({})

    def capture_link(self, scope: ExitStack, tree: bpy.types.NodeTree, path: Path, camera: CameraFrame, raster: Expr, pictures: Mapping[Identifier, Expr], /) -> Outcome[None]:
        """Inserts the capture into existing links while preserving native multi-input ordering."""
        group = (
            combined(color_space(self.config, PyOpenColorIO.ROLE_SCENE_LINEAR), color_space(self.config, PyOpenColorIO.ROLE_DATA))
            .map(partial(self.output, path.stem, raster, path.parent, camera, pictures))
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
            group.map(lambda held: msgspec.structs.replace(held, single=False, saved=Persistence.RUNTIME)).bind(lambda held: held.install(self.namespace, scope=scope)),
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


# --- [TARGETS]


def stack_stages[O: bpy.types.SceneCompositorEffect | bpy.types.CompositorNodeGroup](
    stack: PlacedStack[O], entry: bpy.types.SceneCompositorEffect, evaluated: bpy.types.Scene | None, /
) -> Outcome[tuple[Preparation, ...]]:
    """Returns the effects of every layer to prepare, those of a nested stack first: what runs in an evaluated copy of the scene, or without one all that could at some frame."""

    def targets(nodes: Mapping[Identifier, bpy.types.Node], nested: tuple[PlacedStack[bpy.types.CompositorNodeGroup], ...], layer: StackLayer) -> Outcome[tuple[Preparation, ...]]:
        def led(node: bpy.types.CompositorNodeGroup, found: tuple[Preparation, ...]) -> Outcome[tuple[Preparation, ...]]:
            return settable(node, stack.namespace).map(lambda _: tuple(msgspec.structs.replace(row, nodes=(node, *row.nodes)) for row in found)) if found else Ok(())

        def own(held: Entry) -> Outcome[tuple[Preparation, ...]]:
            node = nodes.get(held.key)
            running = evaluated is None or (layer.use_effects and bool(held.enables) and needs_preparation(held.record))
            if not running or not isinstance(held.record, StagedEffect) or not isinstance(node, bpy.types.CompositorNodeGroup):
                return Ok(())
            return stack.catalog.find(type(held.record)).bind(lambda effect: led(node, (Preparation(entry=entry, effect=effect, record=held, layer=layer),)))

        shown = (stack_stages(held, entry, evaluated).bind(partial(led, held.owner)) for held in nested if held.owner == nodes.get(layer.node))
        return accumulated((*shown, *map(own, layer.effects))).map(lambda found: tuple(itertools.chain.from_iterable(found))) if layer.visible else Ok(())

    nodes = stack.group.map(lambda tree: KeyedTree.of(tree, stack.namespace).nodes)
    return combined(nodes, stack.nested(), stack.structure() if evaluated is None else stack.at(evaluated).read()).bind(
        lambda live, nested, held: accumulated(targets(live, nested, layer) for layer in held.layers).map(lambda found: tuple(itertools.chain.from_iterable(found)))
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
        return found.bind(lambda source: present(entry, "encoding colorspace", entering_space(config, entry, source.identifier)))

    def read(entry: bpy.types.SceneCompositorEffect, space: str) -> Outcome[ImageFile]:
        source = Ok(NOTHING) if native else captured_scene_source(config, space)
        return combined(source, _captured(placed.scene, entry, space, placed.namespace)).bind(
            lambda light, file: converted_image(
                config, bpy.data.colorspace.working_space, file if region is None else msgspec.structs.replace(file, pixels=file.pixels[region.window(*file.pixels.shape[:2])]), source=light
            )
        )

    return typed(bpy.types.SceneCompositorEffect, placed.scene, placed.owner).bind(lambda entry: encoding(entry).bind(partial(read, entry)))


def _captured(scene: bpy.types.Scene, entry: bpy.types.SceneCompositorEffect, space: str, namespace: str, /) -> Outcome[ImageFile]:
    with bpy.context.temp_override(scene=scene), ExitStack() as selected, TemporaryDirectory(dir=bpy.app.tempdir) as directory:
        entries = tuple(scene.compositor_effects)
        selected_at = entries.index(entry)
        unwrap(write(scene.render, {"use_compositing": True}, scope=selected))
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
