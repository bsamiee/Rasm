"""Native compositor outputs addressed by the layer source declarations."""

from contextlib import ExitStack
from functools import cache

import bpy
from expression import Ok

from rasm.addons.lifecycle.identity import Identity
from rasm.compositing.render_layers.nodes import render_layers
from rasm.compositing.render_layers.recombination import Recombined
from rasm.compositing.stacks.layers import Adjustment, LayerStack, NodeSource, RenderPass, StackLayer
from rasm.datablocks.ids.blocks import tracked
from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.paths import subclass
from rasm.nodes.trees.editing import created, new_group
from rasm.nodes.trees.ownership import owned
from rasm.records.faults import accumulated, Outcome
from rasm.render_outputs.view_layers.passes import enabled_outputs


def sources(identity: Identity, scene: bpy.types.Scene, record: LayerStack, tree: bpy.types.NodeTree) -> Outcome[dict[Key, dict[str, str]]]:
    """Reads matching Render Layers and owned node outputs before planning a stack."""
    live = owned(tree, identity.manifest.id)
    requested = (source.layer for layer in record.layers if isinstance((source := layer.source), RenderPass | Recombined))

    def observed(passes: dict[str, dict[str, str]]) -> Outcome[dict[Key, dict[str, str]]]:
        with ExitStack() as scope, bpy.context.temp_override(scene=scene):

            @cache
            def temporary() -> Outcome[bpy.types.CompositorNodeTree]:
                return tracked(scope, bpy.data.node_groups.remove, new_group(bpy.types.CompositorNodeTree, tree.name))

            @cache
            def defaults(kind: type[bpy.types.Node]) -> Outcome[dict[str, str]]:
                return temporary().bind(lambda group: created(group, kind)).map(enabled_outputs)

            def outputs(layer: StackLayer) -> Outcome[dict[str, str]]:
                match layer.source, live.get(layer.node):
                    case RenderPass(layer=name) | Recombined(layer=name), _:
                        return Ok(passes[name])
                    case NodeSource(node=identifier), node if node is not None and node.bl_idname == identifier:
                        return Ok(enabled_outputs(node))
                    case NodeSource(node=identifier), _:
                        return subclass(bpy.types.Node, identifier).bind(defaults)
                    case Adjustment(), _:
                        return Ok({})

            return accumulated(outputs(layer).map(lambda found: (layer.node, found)) for layer in record.layers).map(dict[Key, dict[str, str]])

    return render_layers(scene, requested, lambda _layer, node: Ok(enabled_outputs(node)), live.values()).bind(observed)


__all__ = ["sources"]
