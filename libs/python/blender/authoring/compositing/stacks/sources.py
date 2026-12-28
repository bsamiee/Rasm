"""Native compositor outputs addressed by the layer source declarations."""

from contextlib import ExitStack
from functools import cache

import bpy
from expression import Ok

from rasm.addons.lifecycle.identity import Identity
from rasm.compositing.render_layers.nodes import output_ports, OutputPorts, render_layers
from rasm.compositing.render_layers.recombination import Recombined
from rasm.compositing.stacks.layers import Adjustment, LayerStack, NodeSource, RenderPass, StackLayer
from rasm.datablocks.rna.structs import bpy_type
from rasm.nodes.trees.editing import created, new_group
from rasm.nodes.trees.ownership import owned
from rasm.records.faults import accumulated, Outcome
from rasm.records.fields import Identifier
from rasm.records.transactions import remove_on_exit

# --- [OPERATIONS] -----------------------------------------------------------------------


def sources(identity: Identity, scene: bpy.types.Scene, record: LayerStack, tree: bpy.types.NodeTree) -> Outcome[dict[Identifier, OutputPorts]]:
    """Reads matching Render Layers and owned node outputs before planning a stack."""
    live = owned(tree, identity.manifest.id)
    requested = (source.layer for layer in record.layers if isinstance((source := layer.source), RenderPass | Recombined))

    def observed(passes: dict[str, OutputPorts]) -> Outcome[dict[Identifier, OutputPorts]]:
        with ExitStack() as scope, bpy.context.temp_override(scene=scene):

            @cache
            def temporary() -> Outcome[bpy.types.CompositorNodeTree]:
                return remove_on_exit(scope, bpy.data.node_groups.remove, new_group(bpy.types.CompositorNodeTree, tree.name))

            @cache
            def defaults(kind: type[bpy.types.Node]) -> Outcome[OutputPorts]:
                return temporary().bind(lambda group: created(group, kind)).map(output_ports)

            def outputs(layer: StackLayer) -> Outcome[OutputPorts]:
                match layer.source, live.get(layer.node):
                    case RenderPass(layer=name) | Recombined(layer=name), _:
                        return Ok(passes[name])
                    case NodeSource(node=identifier), node if node is not None and node.bl_idname == identifier:
                        return Ok(output_ports(node))
                    case NodeSource(node=identifier), _:
                        return bpy_type(bpy.types.Node, identifier).bind(defaults)
                    case Adjustment(), _:
                        return Ok({})

            return accumulated(outputs(layer).map(lambda found: (layer.node, found)) for layer in record.layers).map(dict[Identifier, OutputPorts])

    return render_layers(scene, requested, lambda _layer, node: Ok(output_ports(node)), live.values()).bind(observed)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
