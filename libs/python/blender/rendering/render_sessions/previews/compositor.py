"""Preview input images and routed compositor effect instances."""

from collections.abc import Callable, Mapping
from contextlib import ExitStack
from functools import cache, partial
from itertools import chain
from typing import Self

import bpy
from expression import NOTHING, Ok, Option, option, Some, try_downcast
from expression.extra.result import catch
import msgspec
import numpy
from numpy.typing import NDArray
from rasm.image_data.pixels.arrays import filled
from rasm.image_data.sources.tags import Tag

from rasm.addons.lifecycle.identity import Identity
from rasm.compositing.effects.entries import added_entry, Enabled
from rasm.compositing.effects.inputs import inputs_of, restored
from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.evaluation.depsgraph import SceneFrame
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.paths import RnaPath
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import written
from rasm.datablocks.snapshots.records import Snapshot
from rasm.nodes.expressions.terms import Expr
from rasm.nodes.graphs.groups import build_group
from rasm.nodes.graphs.topology import Graph
from rasm.nodes.interfaces.declarations import Interface
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.trees.editing import group_set
from rasm.nodes.trees.reconciliation import install_group
from rasm.nodes.trees.traversal import nested
from rasm.rasters.geometry.frames import Raster, Rectangle
from rasm.records.faults import accumulated, combined, Fault, Outcome
from rasm.records.fields import Identifier
from rasm.records.transactions import remove_on_exit
from rasm.render_sessions.execution.render import reads_render
from rasm.render_sessions.previews.rig import CameraPose, PreviewMesh

# --- [TYPES] ----------------------------------------------------------------------------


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
    time: SceneFrame | None = None

    @property
    def size(self) -> tuple[int, int]:
        """Width and height of the actual input plane or rendered surface."""
        return (source.shape[1], source.shape[0]) if isinstance(source := self.input, numpy.ndarray) else source


# --- [OPERATIONS] -----------------------------------------------------------------------


def compose_preview(identity: Identity, staging: Staging, scene: bpy.types.Scene, release: ExitStack, /, *, image_owner: Ownership[bpy.types.Image], input_key: Identifier) -> Outcome[None]:
    """Installs the input, routed entries and optional placement under the preview scene's lifetime."""
    width, height = staging.size
    greater = max(width, height)
    rasters = Some(staging.rasters.default_with(lambda: (raster := Raster(bounds=Rectangle(right=width / greater, top=height / greater), shape=(height, width)), raster)))

    def copied(held: RoutedEntry, entry: bpy.types.SceneCompositorEffect) -> Outcome[None]:
        return (
            combined(inputs_of(held.entry).bind(Snapshot.capture), inputs_of(entry))
            .bind(lambda snapshot, inputs: snapshot.apply(inputs).outcome)
            .bind(lambda _: restored(identity, entry, held.values).map(lambda _: None) if held.values is not None else Ok(None))
        )

    @cache
    def isolated(tree: bpy.types.NodeTree) -> Outcome[bpy.types.NodeTree]:
        """Copies the groups that can write files or publish viewers, preserving shared pure subgraphs."""
        outputs = tuple(node.name for node in tree.nodes if isinstance(node, bpy.types.CompositorNodeOutputFile | bpy.types.CompositorNodeViewer) and not node.mute)
        children = {node.name: group for node in tree.nodes if isinstance(node, bpy.types.CompositorNodeGroup) and (group := node.node_tree) is not None}

        def staged(groups: tuple[bpy.types.NodeTree, ...]) -> Outcome[bpy.types.NodeTree]:
            changed = tuple((name, held) for (name, source), held in zip(children.items(), groups, strict=True) if source != held)
            if not (outputs or changed):
                return Ok(tree)

            def redirected(copy: bpy.types.NodeTree) -> Outcome[bpy.types.NodeTree]:
                return accumulated(chain((written(copy.nodes[name], ("mute",), value=True) for name in outputs), (group_set(copy.nodes[name], child) for name, child in changed))).map(lambda _: copy)

            refused = partial(Fault.of, BlenderReason.REFUSED, tree, member="copy")
            copied_tree = catch(tree.copy, exception=RuntimeError)().map_error(refused).bind(lambda copy: option.of_optional(copy).to_result_with(refused))
            return remove_on_exit(release, bpy.data.node_groups.remove, copied_tree).bind(redirected)

        return accumulated(map(isolated, children.values())).bind(staged)

    with bpy.context.temp_override(scene=scene):
        return (
            option
            .of_optional(try_downcast(numpy.ndarray, staging.input))
            .map(lambda pixels: build_preview_input(identity, pixels, image_owner, input_key).bind(lambda group: added_entry(release, scene, group)).map(lambda _: None))
            .default_value(Ok(None))
            .bind(lambda _: accumulated(isolated(held.group).bind(lambda tree: added_entry(release, scene, tree)).bind(lambda entry: copied(held, entry)) for held in staging.entries))
            .bind(lambda _: staging.place(release, identity, staging.source, scene, rasters) if staging.place is not None else Ok(None))
        )


def build_preview_input(identity: Identity, pixels: NDArray[numpy.float32], image_owner: Ownership[bpy.types.Image], input_key: Identifier, /) -> Outcome[bpy.types.NodeTree]:
    """Returns the group reading pixels through a runtime image."""
    height, width, _ = pixels.shape
    tag = Tag(space=Some(bpy.data.colorspace.working_space), alpha=Some("PREMUL"))

    def new_image() -> Outcome[bpy.types.Image]:
        return catch(bpy.data.images.new, exception=RuntimeError)("Preview Input", width=width, height=height, alpha=True, float_buffer=True).map_error(
            partial(Fault.of, BlenderReason.REFUSED, image_owner.key)
        )

    def graphed(image: bpy.types.Image) -> Outcome[bpy.types.NodeTree]:
        source = Expr(kind=bpy.types.CompositorNodeImage, members={"image": IdName.of(image)}, socket="Image", socket_type=bpy.types.NodeSocketColor)
        face = Interface(outputs=(Socket(key="image", name="Image", kind=bpy.types.NodeSocketColor),))
        return (
            (Ok(None) if tuple(image.size) == (width, height) else catch(image.scale, exception=RuntimeError)(width, height).map_error(partial(Fault.of, BlenderReason.REFUSED, image_owner.key)))
            .bind(lambda _: filled(image, pixels))
            .bind(lambda _: build_group(input_key, face, {"image": source}, bpy.types.CompositorNodeTree, name=Some("Preview Input")))
            .bind(lambda group: install_group(msgspec.structs.replace(group, saved=Persistence.RUNTIME), identity.manifest.id))
        )

    return image_owner.acquire(identity.manifest.id, new_image, filled=lambda image: tag.applied(image).map(lambda _: image)).bind(graphed)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RoutedEntry", "Staging", "compose_preview"]
