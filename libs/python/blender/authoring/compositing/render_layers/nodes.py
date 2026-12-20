"""Render Layers node acquisition for compositor graph assembly."""

from collections.abc import Callable, Iterable
from contextlib import ExitStack
import functools

import bpy
from expression import Ok, option

from rasm.datablocks.ids.blocks import tracked
from rasm.datablocks.rna.writes import written
from rasm.nodes.trees.editing import created, new_group
from rasm.records.faults import accumulated, Outcome
from rasm.render_outputs.view_layers.selection import layer_of


def render_layers[T](
    scene: bpy.types.Scene, layers: Iterable[str], read: Callable[[bpy.types.ViewLayer, bpy.types.CompositorNodeRLayers], Outcome[T]], nodes: Iterable[bpy.types.Node] = ()
) -> Outcome[dict[str, T]]:
    """Reads each requested layer's native pass declaration while its Render Layers node is live."""
    borrowed = {node.layer: node for node in nodes if isinstance(node, bpy.types.CompositorNodeRLayers) and node.scene == scene}

    def observed(requested: tuple[bpy.types.ViewLayer, ...]) -> Outcome[dict[str, T]]:
        if not requested:
            return Ok({})
        with ExitStack() as scope, bpy.context.temp_override(scene=scene):
            requested[0].update_render_passes()

            @functools.cache
            def temporary() -> Outcome[bpy.types.CompositorNodeRLayers]:
                made = new_group(bpy.types.CompositorNodeTree, bpy.types.CompositorNodeRLayers.__name__)
                return (
                    tracked(scope, bpy.data.node_groups.remove, made)
                    .bind(lambda tree: created(tree, bpy.types.CompositorNodeRLayers))
                    .bind(lambda node: written(node, ("scene",), scene).map(lambda _: node))
                )

            def declared(layer: bpy.types.ViewLayer) -> Outcome[T]:
                return (
                    option
                    .of_optional(borrowed.get(layer.name))
                    .map(functools.partial(read, layer))
                    .default_with(lambda: temporary().bind(lambda node: written(node, ("layer",), layer.name).bind(lambda _: read(layer, node))))
                )

            return accumulated(declared(layer).map(lambda found: (layer.name, found)) for layer in requested).map(dict[str, T])

    return accumulated(layer_of(scene, name) for name in dict.fromkeys(layers)).bind(observed)


__all__ = ["render_layers"]
