"""Render Layers and File Output nodes of a compositor tree, and the links between their sockets and what each socket stands for."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from functools import cache, partial
from typing import ClassVar, override, TYPE_CHECKING

import bpy
from expression import Ok, option
from expression.collections import seq
import msgspec

from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import write
from rasm.nodes.expressions.values import Expr
from rasm.nodes.interfaces.items import DeclaredItems, Item, ItemCollection, NodeItems
from rasm.nodes.trees.declarations import read_declaration, write_declaration
from rasm.nodes.trees.editing import new_group, new_node
from rasm.nodes.trees.links import links_of, nested
from rasm.records.faults import accumulated, Outcome
from rasm.records.fields import Identifier
from rasm.records.transactions import remove_on_exit
from rasm.render.formats import OutputFormat
from rasm.render.view_layers.selection import layer_of
from rasm.render_jobs.outputs import Output

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums


# --- [TYPES] ----------------------------------------------------------------------------


class FileLabels(msgspec.Struct, frozen=True, kw_only=True):
    """Render layer, output class, and channel labels carried by a producing File Output node."""

    layer: str
    output: Output
    channels: Mapping[str, str]


class FileItem(Item, frozen=True, kw_only=True):
    """`NodeCompositorFileOutputItem` members, `format` overriding the node's when `override_node_format` is set. `label` is the pass it holds where its name states another."""

    socket_type: "rna_enums.NodeSocketDataTypeItems"
    vector_socket_dimensions: int | msgspec.UnsetType = msgspec.UNSET
    override_node_format: bool | msgspec.UnsetType = msgspec.UNSET
    save_as_render: bool | msgspec.UnsetType = msgspec.UNSET
    format: OutputFormat | msgspec.UnsetType = msgspec.UNSET
    label: str | None = None
    key: Identifier | None = None

    @property
    @override
    def address(self) -> str:
        return self.name if self.key is None else self.key

    @property
    @override
    def arguments(self) -> tuple[str, ...]:
        return (self.socket_type,)

    @override
    def members(self, definition: bpy.types.Struct, /) -> Mapping[str, Value]:
        stated = ((name, getattr(self, name)) for name in ("socket_type", "vector_socket_dimensions", "override_node_format", "save_as_render"))
        return {**{name: value for name, value in stated if value is not msgspec.UNSET}, **({} if self.format is msgspec.UNSET else self.format.members("format"))}


class _Notes(msgspec.Struct, frozen=True, kw_only=True):
    """What a File Output node keeps beside its items: its labels, and the pass of each item by its key."""

    labels: FileLabels | None = None
    passes: Mapping[str, str] = msgspec.field(default_factory=dict)


class FileItems(DeclaredItems, frozen=True, kw_only=True):
    """Items of a File Output node by key, which reaches the socket of each whatever name Blender gave it."""

    items: Mapping[str, FileItem]
    labels: FileLabels | None = None
    slot: ClassVar[Identifier] = "file_notes"

    @property
    @override
    def declared(self) -> tuple[tuple[ItemCollection, tuple[FileItem, ...]], ...]:
        return ((ItemCollection.FILE, tuple(msgspec.structs.replace(item, key=key) for key, item in self.items.items())),)

    @property
    def _notes(self) -> _Notes:
        labels = None if self.labels is None else msgspec.structs.replace(self.labels, channels=dict(self.labels.channels))
        return _Notes(labels=labels, passes={key: item.label for key, item in self.items.items() if item.label is not None})

    @staticmethod
    def read(live: bpy.types.CompositorNodeOutputFile, namespace: str, /) -> Outcome[tuple[FileLabels | None, tuple[tuple[bpy.types.NodeCompositorFileOutputItem, str], ...]]]:
        """Reads a producing node's labels and native items in socket order, each with the pass it holds."""
        inputs = () if live.mute or live.inputs is None else tuple(zip(live.file_output_items, live.inputs))
        connected = tuple((item, socket) for item, socket in inputs if socket.enabled and any(link.is_valid and not link.is_muted for link in links_of(socket)))
        if not connected:
            return Ok((None, ()))
        outputs = inputs if live.format.file_format == "OPEN_EXR_MULTILAYER" else connected
        notes = read_declaration(live, namespace, _Notes, slot=FileItems.slot) or _Notes()

        def named(native: NodeItems) -> tuple[FileLabels | None, tuple[tuple[bpy.types.NodeCompositorFileOutputItem, str], ...]]:
            passes = {binding.identifier: label for binding in native.stored or () if binding.address is not None and (label := notes.passes.get(binding.address)) is not None}
            return notes.labels, tuple((item, passes.get(socket.identifier, item.name)) for item, socket in outputs)

        return NodeItems.of(live, ItemCollection.FILE.value, namespace, partial(ItemCollection.FILE.owned, live)).map(named)

    @override
    def holds(self, live: bpy.types.Node, namespace: str, /) -> Outcome[bool]:
        return super().holds(live, namespace).map(lambda held: held and read_declaration(live, namespace, _Notes, slot=self.slot) == self._notes)

    @override
    def apply(self, live: bpy.types.Node, namespace: str, scope: ExitStack | None, rollback: ExitStack, /) -> Outcome[None]:
        return super().apply(live, namespace, scope, rollback).bind(lambda _: write_declaration(live, namespace, self._notes, rollback, slot=self.slot)).map(lambda _: None)


type OutputPorts = Mapping[str, tuple[str, type[bpy.types.NodeSocket]]]

# --- [OPERATIONS] -----------------------------------------------------------------------


def file_output_nodes(scene: bpy.types.Scene, /) -> tuple[bpy.types.CompositorNodeOutputFile, ...]:
    """Returns the File Output nodes in the effects of a scene, without those of a linked group, which keep their paths."""
    trees = nested(effect.node_group for effect in scene.compositor_effects if effect.node_group is not None)
    return tuple(node for tree in trees if tree.is_editable for node in tree.nodes if isinstance(node, bpy.types.CompositorNodeOutputFile))


def output_ports(node: bpy.types.Node, /) -> OutputPorts:
    """Read enabled outputs by name, preserving their native identifiers and types."""
    return {socket.name: (socket.identifier, type(socket)) for socket in node.outputs if socket.enabled and not isinstance(socket, bpy.types.NodeSocketVirtual)}


def render_layer(scene: bpy.types.Scene, layer: str, /) -> Expr:
    """Read the Combined output of a scene view layer."""
    return Expr(kind=bpy.types.CompositorNodeRLayers, members={"scene": IdName.of(scene), "layer": layer}, socket="Image", socket_type=bpy.types.NodeSocketColor)


def render_layers[T](
    scene: bpy.types.Scene, layers: Iterable[str], read: Callable[[bpy.types.ViewLayer, bpy.types.CompositorNodeRLayers], Outcome[T]], nodes: Iterable[bpy.types.Node] = ()
) -> Outcome[dict[str, T]]:
    """Reads each requested layer's native pass declaration while its Render Layers node is live."""

    def observed(requested: tuple[bpy.types.ViewLayer, ...]) -> Outcome[dict[str, T]]:
        borrowed = {node.layer: node for node in nodes if isinstance(node, bpy.types.CompositorNodeRLayers) and node.scene == scene}
        with bpy.context.temp_override(scene=scene), ExitStack() as scope:
            seq.iter(lambda layer: layer.update_render_passes())(requested)

            @cache
            def temporary() -> Outcome[bpy.types.CompositorNodeRLayers]:
                return (
                    remove_on_exit(scope, bpy.data.node_groups.remove, new_group(bpy.types.CompositorNodeTree, bpy.types.CompositorNodeRLayers.__name__))
                    .bind(lambda tree: new_node(tree, bpy.types.CompositorNodeRLayers))
                    .bind(lambda node: write(node, {"scene": scene}).map(lambda _: node))
                )

            def declared(layer: bpy.types.ViewLayer) -> Outcome[T]:
                return (
                    option
                    .of_optional(borrowed.get(layer.name))
                    .map(lambda node: read(layer, node))
                    .default_with(lambda: temporary().bind(lambda node: write(node, {"layer": layer.name}).bind(lambda _: read(layer, node))))
                )

            return accumulated(declared(layer).map(lambda found: (layer.name, found)) for layer in requested).map(dict[str, T])

    requested = tuple(dict.fromkeys(layers))
    return accumulated(layer_of(scene, name) for name in requested).bind(observed) if requested else Ok({})


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["FileItem", "FileItems", "FileLabels", "OutputPorts", "output_ports", "render_layer", "render_layers"]
