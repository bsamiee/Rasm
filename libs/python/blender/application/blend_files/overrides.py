"""Library overrides: creating them, listing what they change and bringing them back in step with their library."""

from collections.abc import Callable
from typing import Self

import bpy
from expression import Error, Ok, option
import msgspec

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import parsed_path
from rasm.datablocks.rna.structs import owning_id
from rasm.records.faults import accumulated, Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------


class OverrideResync(msgspec.Struct, frozen=True, kw_only=True):
    """What Blender's resync left for a person: libraries to open and save again, and objects their hierarchy no longer places."""

    libraries: tuple[IdReference[bpy.types.Library], ...]
    leftovers: tuple[IdReference[bpy.types.Object], ...]

    @classmethod
    def current(cls) -> Self:
        """Reads the session's flagged libraries and Blender's `OVERRIDE_RESYNC_LEFTOVERS` collection."""
        leftovers: bpy.types.Collection | None = bpy.data.collections.get("OVERRIDE_RESYNC_LEFTOVERS")
        return cls(
            libraries=tuple(IdReference.of(library) for library in bpy.data.libraries if library.needs_liboverride_resync),
            leftovers=tuple(map(IdReference.of, leftovers.all_objects)) if leftovers is not None else (),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def create_override[T: bpy.types.ID](block: T, /, *, remap_local_usages: bool = False) -> Outcome[T]:
    """Overrides one linked data-block. `remap_local_usages` points local users of the linked one at the override."""
    return _created(block, lambda: block.override_create(remap_local_usages=remap_local_usages))


def create_override_hierarchy[T: bpy.types.ID](block: T, view_layer: bpy.types.ViewLayer, /, *, reference: bpy.types.ID | None = None, do_fully_editable: bool = False) -> Outcome[T]:
    """Overrides a linked object or collection with what it depends on and places it in a view layer, beside `reference` when given."""
    scene = owning_id(view_layer, bpy.types.Scene).to_result_with(lambda: Fault.of(Reason.ABSENT, view_layer, member="scene"))
    return scene.bind(lambda held: _created(block, lambda: block.override_hierarchy_create(held, view_layer, reference=reference, do_fully_editable=do_fully_editable)))


def _created[T: bpy.types.ID](block: T, create: Callable[[], bpy.types.ID | None], /) -> Outcome[T]:
    return bpy_call(block, create).bind(lambda made: Ok(made) if isinstance(made, type(block)) else Error(Fault.of(Reason.ABSENT, block, member="library override")))


def overridden_properties(block: bpy.types.ID, /) -> Outcome[tuple[Descriptor[bpy.types.Property], ...]]:
    """Lists the properties a data-block's override changes."""
    return _override(block).bind(lambda held: accumulated(parsed_path(item.rna_path).bind(lambda path: Descriptor.resolve(block, path, bpy.types.Property)) for item in tuple(held.properties)))


def resync_override(
    block: bpy.types.ID,
    scene: bpy.types.Scene,
    /,
    *,
    view_layer: bpy.types.ViewLayer | None = None,
    residual_storage: bpy.types.Collection | None = None,
    do_hierarchy_enforce: bool = False,
    do_whole_hierarchy: bool = False,
) -> Outcome[None]:
    """Rebuilds an override hierarchy from its library, keeping the changes made to it. Arguments are those of `bpy.types.IDOverrideLibrary.resync`."""

    def resynced(held: bpy.types.IDOverrideLibrary) -> bool:
        return held.resync(scene, view_layer=view_layer, residual_storage=residual_storage, do_hierarchy_enforce=do_hierarchy_enforce, do_whole_hierarchy=do_whole_hierarchy)

    return _override(block).bind(lambda held: bpy_call(block, resynced, held)).filter_with(bool, lambda _: Fault.of(Reason.ABSENT, block, member="linked reference")).map(lambda _: None)


def _override(block: bpy.types.ID, /) -> Outcome[bpy.types.IDOverrideLibrary]:
    return option.of_optional(block.override_library).to_result_with(lambda: Fault.of(Reason.ABSENT, block, member="library override"))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["OverrideResync", "create_override", "create_override_hierarchy", "overridden_properties", "resync_override"]
