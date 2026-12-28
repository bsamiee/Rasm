"""Render Layers node acquisition for compositor graph assembly."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from functools import cache

import bpy
from expression import Ok, option
from expression.collections import seq

from rasm.datablocks.ids.references import IdName
from rasm.datablocks.rna.writes import written
from rasm.nodes.expressions.terms import Expr
from rasm.nodes.trees.editing import created, new_group
from rasm.records.faults import accumulated, Outcome
from rasm.records.transactions import remove_on_exit
from rasm.render_outputs.view_layers.selection import layer_of

# --- [TYPES] ----------------------------------------------------------------------------

type OutputPorts = Mapping[str, tuple[str, type[bpy.types.NodeSocket]]]

# --- [OPERATIONS] -----------------------------------------------------------------------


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
        with ExitStack() as scope, bpy.context.temp_override(scene=scene):
            seq.iter(lambda layer: layer.update_render_passes())(requested)

            @cache
            def temporary() -> Outcome[bpy.types.CompositorNodeRLayers]:
                return (
                    remove_on_exit(scope, bpy.data.node_groups.remove, new_group(bpy.types.CompositorNodeTree, bpy.types.CompositorNodeRLayers.__name__))
                    .bind(lambda tree: created(tree, bpy.types.CompositorNodeRLayers))
                    .bind(lambda node: written(node, ("scene",), scene).map(lambda _: node))
                )

            def declared(layer: bpy.types.ViewLayer) -> Outcome[T]:
                return (
                    option
                    .of_optional(borrowed.get(layer.name))
                    .map(lambda node: read(layer, node))
                    .default_with(lambda: temporary().bind(lambda node: written(node, ("layer",), layer.name).bind(lambda _: read(layer, node))))
                )

            return accumulated(declared(layer).map(lambda found: (layer.name, found)) for layer in requested).map(dict[str, T])

    requested = tuple(dict.fromkeys(layers))
    return accumulated(layer_of(scene, name) for name in requested).bind(observed) if requested else Ok({})


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["OutputPorts", "output_ports", "render_layer", "render_layers"]
