"""Resolve active, descendant, and scoped objects in native view layers."""

from collections import defaultdict

import bpy
from expression import option
from expression.collections import seq

from rasm.datablocks.ids.scopes import Objects, Scenes, Scope, Selection, ViewLayers
from rasm.datablocks.rna.structs import context_member
from rasm.records.faults import combined, Fault, Outcome, Reason

# --- [OPERATIONS] -----------------------------------------------------------------------


def active_object(view_layer: bpy.types.ViewLayer) -> Outcome[bpy.types.Object]:
    """Returns active object of view layer, `absent` when none is active."""
    objects = view_layer.objects
    return option.of_optional(objects.active).to_result_with(lambda: Fault.of(Reason.ABSENT, objects, member="active"))


def descendants(item: bpy.types.Object, view_layer: bpy.types.ViewLayer) -> tuple[bpy.types.Object, ...]:
    """Returns descendants of object the view layer holds, at any depth."""
    held = frozenset(view_layer.objects)
    return tuple(child for child in item.children_recursive if child in held)


def targets(scope: Scope, context: bpy.types.Context) -> Outcome[tuple[tuple[bpy.types.Object, tuple[bpy.types.ViewLayer, ...]], ...]]:
    """Returns scope objects once with their view layers."""

    def reaching(layers: tuple[bpy.types.ViewLayer, ...]) -> tuple[tuple[bpy.types.Object, tuple[bpy.types.ViewLayer, ...]], ...]:
        held: defaultdict[bpy.types.Object, list[bpy.types.ViewLayer]] = defaultdict(list)
        seq.iter(lambda row: held[row[0]].append(row[1]))((item, layer) for layer in layers for item in layer.objects)
        return tuple((item, tuple(owners)) for item, owners in held.items())

    match scope:
        case Scenes(names=names) | ViewLayers(scenes=names):
            return ViewLayers(scenes=names).owners(context).map(reaching)
        case Selection() | Objects():
            return combined(scope.owners(context), context_member(context, bpy.types.ViewLayer)).map(lambda owners, view_layer: tuple((item, (view_layer,)) for item in owners))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["active_object", "descendants", "targets"]
