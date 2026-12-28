"""Effects of a layer stack that work outside the compositor, in the order they run."""

from collections.abc import Mapping
import itertools

import bpy
from expression import Ok

from rasm.compositing.effects.declaration import CompositorEffect, Entry, StagedEffect
from rasm.compositing.stacks.layers import StackLayer
from rasm.compositing.stacks.store import PlacedStack
from rasm.compositing.stacks.values import effects_key
from rasm.nodes.trees.keys import KeyedTree
from rasm.records.faults import accumulated, combined, Outcome
from rasm.records.fields import Identifier

# --- [TYPES] ----------------------------------------------------------------------------

type GroupPath = tuple[bpy.types.CompositorNodeGroup, ...]
type StageTarget = tuple[GroupPath, CompositorEffect, Entry, Mapping[GroupPath, tuple[Identifier, ...]]]

# --- [OPERATIONS] -----------------------------------------------------------------------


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
            return stack.effects.catalog.find(type(entry.record)).map(lambda effect: (((node,), effect, entry, {(): (layer.key, effects_key(layer), entry.key)}),))

        return accumulated((*map(inside, nested), *map(own, layer.effects))).map(lambda found: tuple(itertools.chain.from_iterable(found)))

    return combined(stack.tree, stack.nested(), stack.structure()).bind(
        lambda tree, nested, held: accumulated(targets(tree, nested, layer) for layer in held.layers).map(lambda found: tuple(itertools.chain.from_iterable(found)))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
