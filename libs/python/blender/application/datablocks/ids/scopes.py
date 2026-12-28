"""Scenes, view layers and objects a command acts on, chosen by the context or by name."""

from collections import defaultdict
from collections.abc import Mapping
from functools import partial
from types import MappingProxyType
from typing import ClassVar, Protocol

import bpy
from expression import Ok, option
from expression.extra.result import catch

from rasm.datablocks.rna.structs import BpyStruct, context_member
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.structs import Case

# --- [TYPES] ----------------------------------------------------------------------------


class Scoped[O: BpyStruct = BpyStruct](Protocol):
    """Context-selected owners of one struct type."""

    @property
    def owner_type(self) -> type[O]:
        """Owner struct type."""
        ...

    def owners(self, context: bpy.types.Context, /) -> Outcome[tuple[O, ...]]:
        """Returns selected owners in stable order."""
        ...


type Scope = Scenes | ViewLayers | Selection | Objects


class Scenes(Case, frozen=True, kw_only=True):
    """Named or every non-runtime scene in file order."""

    owner_type: ClassVar[type[bpy.types.Scene]] = bpy.types.Scene
    names: tuple[str, ...] | None = None

    def owners(self, _context: bpy.types.Context) -> Outcome[tuple[bpy.types.Scene, ...]]:
        """Returns scenes, absent fault per missing name."""
        return (
            option
            .of_optional(self.names)
            .map(lambda names: accumulated(catch(lambda: bpy.data.scenes[name], exception=KeyError)().map_error(partial(Fault.of, Reason.ABSENT, bpy.data.scenes, member=name)) for name in names))
            .default_with(lambda: Ok(tuple(scene for scene in bpy.data.scenes if not scene.is_runtime_data)))
        )


class ViewLayers(Case, frozen=True, kw_only=True):
    """View layers of selected scenes."""

    owner_type: ClassVar[type[bpy.types.ViewLayer]] = bpy.types.ViewLayer
    scenes: tuple[str, ...] | None = None

    def owners(self, context: bpy.types.Context) -> Outcome[tuple[bpy.types.ViewLayer, ...]]:
        """Returns view layers in scene and layer order."""
        return Scenes(names=self.scenes).owners(context).map(lambda owners: tuple(layer for scene in owners for layer in scene.view_layers))


class Selection(Case, frozen=True, kw_only=True):
    """Objects selected in context view layer."""

    owner_type: ClassVar[type[bpy.types.Object]] = bpy.types.Object

    @staticmethod
    def owners(context: bpy.types.Context) -> Outcome[tuple[bpy.types.Object, ...]]:
        """Returns selected objects in view layer order."""
        return context_member(context, bpy.types.ViewLayer).map(lambda layer: tuple(layer.objects.selected))


class Objects(Case, frozen=True, kw_only=True):
    """Objects of named collection and its descendants."""

    owner_type: ClassVar[type[bpy.types.Object]] = bpy.types.Object
    collection: str

    def owners(self, _context: bpy.types.Context) -> Outcome[tuple[bpy.types.Object, ...]]:
        """Returns collection objects."""
        return (
            catch(lambda: bpy.data.collections[self.collection], exception=KeyError)()
            .map_error(partial(Fault.of, Reason.ABSENT, bpy.data.collections, member=self.collection))
            .map(lambda collection: tuple(collection.all_objects))
        )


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

__all__ = ["Objects", "Scenes", "Scope", "Scoped", "Selection", "ViewLayers", "active_object", "descendants", "scope_objects"]
