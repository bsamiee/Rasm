"""What each collection does in a view layer, and a view layer for each collection."""

from collections.abc import Mapping
from contextlib import ExitStack
from enum import auto, Enum
from types import MappingProxyType
from typing import Final

import bpy
from expression import Ok, option

from rasm.datablocks.objects.collections import layer_collections
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.records.faults import accumulated, Fault, Outcome, Reason
from rasm.records.transactions import commit, remove_on_exit

# --- [VALUES] ---------------------------------------------------------------------------

RESTRICTIONS: Final[Mapping[str, Descriptor[bpy.types.BoolProperty]]] = MappingProxyType({
    prop.identifier: Descriptor(root=bpy.types.LayerCollection, prop=prop) for prop in bpy.types.LayerCollection.bl_rna.properties if isinstance(prop, bpy.types.BoolProperty) and not prop.is_readonly
})

# --- [TYPES] ----------------------------------------------------------------------------


class Extent(Enum):
    """Collections of a view layer a restriction reaches."""

    ONE = auto()
    CHILDREN = auto()
    ISOLATE = auto()


# --- [OPERATIONS] -----------------------------------------------------------------------


def restrict_collection(layer: bpy.types.ViewLayer, collection: bpy.types.LayerCollection, restriction: str, /, *, value: bool = True, extent: Extent = Extent.ONE) -> Outcome[int]:
    """Sets what a collection does in a view layer.

    `restriction` is a flag of `LayerCollection`, such as `exclude`, `holdout` or `indirect_only`. `Extent.CHILDREN` also sets the collections inside.
    `Extent.ISOLATE` sets the branch the collection is in, and gives every other collection of the layer the opposite value.

    Returns:
        How many collections changed.
    """
    root = layer.layer_collection
    writes: tuple[tuple[bpy.types.LayerCollection, bool], ...]
    match extent:
        case Extent.ONE:
            writes = ((collection, value),)
        case Extent.CHILDREN:
            writes = tuple((node, value) for node, _ in layer_collections(collection))
        case Extent.ISOLATE:
            branches = tuple(layer_collections(root))
            ancestors = next((ancestors for node, ancestors in branches if node == collection), ())
            lineage = frozenset((*ancestors, collection))
            writes = tuple((node, value == (node in lineage or collection in parents)) for node, parents in branches)
    return (
        option
        .of_optional(RESTRICTIONS.get(restriction))
        .to_result_with(lambda: Fault.of(Reason.ABSENT, bpy.types.LayerCollection, member=restriction))
        .bind(lambda flag: accumulated(flag.write(node, state) for node, state in writes if node != root))
        .map(lambda priors: sum(prior.is_some() for prior in priors))
    )


def split_layers(scene: bpy.types.Scene, others: str = "indirect_only", /, *, scope: ExitStack | None = None) -> Outcome[tuple[bpy.types.ViewLayer, ...]]:
    """Adds a view layer for each top-level collection that no layer isolates yet.

    In its own layer a collection renders alone, and `others` is the restriction the rest take there. A fault removes every added layer again, as does the scope when it closes.

    Returns:
        The added layers, none when each collection has a layer of its own.
    """

    def split(flag: Descriptor[bpy.types.BoolProperty]) -> Outcome[tuple[bpy.types.ViewLayer, ...]]:
        shown = (tuple(child.collection for child in layer.layer_collection.children if flag.read(child) is False) for layer in scene.view_layers)
        isolated = frozenset(held[0] for held in shown if len(held) == 1)
        with ExitStack() as rollback:

            def made(collection: bpy.types.Collection) -> Outcome[bpy.types.ViewLayer]:
                def configured(layer: bpy.types.ViewLayer) -> Outcome[bpy.types.ViewLayer]:
                    return (
                        option
                        .of_optional(next((child for child in layer.layer_collection.children if child.collection == collection), None))
                        .to_result_with(lambda: Fault.of(Reason.ABSENT, layer, member=collection.name))
                        .bind(lambda branch: restrict_collection(layer, branch, others, value=False, extent=Extent.ISOLATE))
                        .map(lambda _: layer)
                    )

                return remove_on_exit(rollback, scene.view_layers.remove, Ok(scene.view_layers.new(collection.name))).bind(configured)

            return commit(accumulated(made(collection) for collection in scene.collection.children if collection not in isolated), rollback, scope)

    return option.of_optional(RESTRICTIONS.get(others)).to_result_with(lambda: Fault.of(Reason.ABSENT, bpy.types.LayerCollection, member=others)).bind(split)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Extent", "restrict_collection", "split_layers"]
