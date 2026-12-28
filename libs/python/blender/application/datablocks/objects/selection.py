"""The active object, the objects below another, and the objects a scope names, as view layers hold them."""

from collections import defaultdict
from collections.abc import Mapping
from types import MappingProxyType

import bpy
from expression import option

from rasm.datablocks.ids.scopes import Objects, Scenes, Scope, Selection, ViewLayers
from rasm.datablocks.rna.structs import context_member
from rasm.records.faults import combined, Fault, Outcome, Reason

# --- [OPERATIONS] -----------------------------------------------------------------------


def active_object(view_layer: bpy.types.ViewLayer, /) -> Outcome[bpy.types.Object]:
    """Returns the active object of a view layer, an absent fault when none is active."""
    objects = view_layer.objects
    return option.of_optional(objects.active).to_result_with(lambda: Fault.of(Reason.ABSENT, objects, member="active"))


def descendants(item: bpy.types.Object, view_layer: bpy.types.ViewLayer, /) -> tuple[bpy.types.Object, ...]:
    """Returns the objects parented below another at any depth, those the view layer holds."""
    held = frozenset(view_layer.objects)
    return tuple(child for child in item.children_recursive if child in held)


def scope_objects(scope: Scope, context: bpy.types.Context, /) -> Outcome[Mapping[bpy.types.Object, tuple[bpy.types.ViewLayer, ...]]]:
    """Returns each object of a scope once with the view layers that hold it, the context's own for a selection or a collection."""

    def held(layers: tuple[bpy.types.ViewLayer, ...]) -> Mapping[bpy.types.Object, tuple[bpy.types.ViewLayer, ...]]:
        rows: defaultdict[bpy.types.Object, tuple[bpy.types.ViewLayer, ...]] = defaultdict(tuple)
        for layer in layers:
            for item in layer.objects:
                rows[item] += (layer,)
        return MappingProxyType(rows)

    match scope:
        case Scenes(names=names) | ViewLayers(scenes=names):
            return ViewLayers(scenes=names).owners(context).map(held)
        case Selection() | Objects():
            return combined(scope.owners(context), context_member(context, bpy.types.ViewLayer)).map(lambda items, layer: MappingProxyType(dict.fromkeys(items, (layer,))))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["active_object", "descendants", "scope_objects"]
