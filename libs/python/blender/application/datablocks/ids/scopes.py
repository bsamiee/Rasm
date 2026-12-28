"""Context-selected Blender scenes, view layers, and objects."""

from functools import partial
from typing import ClassVar, Protocol

import bpy
from expression import Ok, option
from expression.extra.result import catch

from rasm.datablocks.rna.structs import BpyStruct, context_member
from rasm.records.faults import accumulated, Fault, Outcome, Reason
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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Objects", "Scenes", "Scope", "Scoped", "Selection", "ViewLayers"]
