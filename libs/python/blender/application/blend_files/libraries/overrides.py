"""Override edits, hierarchy rebuilding and resynchronization."""

from collections.abc import Callable
from functools import partial
from typing import Self

import bpy
from expression import option
from expression.extra.result import catch
import msgspec

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import parsed_path
from rasm.records.faults import accumulated, Fault, Outcome, Reason

# --- [TYPES] ----------------------------------------------------------------------------


class OverrideResync(msgspec.Struct, frozen=True, kw_only=True):
    """Libraries needing resave after resync, paired with resync leftover object handles."""

    libraries: tuple[IdReference[bpy.types.Library], ...]
    leftovers: tuple[IdReference[bpy.types.Object], ...]

    @classmethod
    def read(cls) -> Self:
        """Returns resync-flagged libraries and `OVERRIDE_RESYNC_LEFTOVERS` objects."""
        leftovers = catch(lambda: bpy.data.collections["OVERRIDE_RESYNC_LEFTOVERS"], exception=KeyError)().to_option()
        return cls(
            libraries=tuple(IdReference.of(library) for library in bpy.data.libraries if library.needs_liboverride_resync),
            leftovers=tuple(IdReference.of(block) for held in leftovers.to_list() for block in held.all_objects),
        )


# --- [OPERATIONS] -----------------------------------------------------------------------


def override_made[T: bpy.types.ID](block: T, make: Callable[[T], T | None], /) -> Outcome[T]:
    """Creates an override through `ID.override_create` or `ID.override_hierarchy_create`."""
    return (
        catch(make, exception=RuntimeError)(block)
        .map_error(partial(Fault.of, BlenderReason.REFUSED, block))
        .bind(lambda held: option.of_optional(held).to_result_with(lambda: Fault.of(Reason.ABSENT, block, member="override_library")))
    )


def overridden[R](block: bpy.types.ID, call: Callable[[bpy.types.IDOverrideLibrary], R], /) -> Outcome[R]:
    """Runs an `IDOverrideLibrary` operation on the ID's override."""
    return (
        option
        .of_optional(block.override_library)
        .to_result_with(lambda: Fault.of(Reason.ABSENT, block, member="override_library"))
        .bind(lambda held: catch(call, exception=RuntimeError)(held).map_error(partial(Fault.of, BlenderReason.REFUSED, held)))
    )


def override_resynced(
    block: bpy.types.ID,
    scene: bpy.types.Scene,
    *,
    view_layer: bpy.types.ViewLayer | None = None,
    residual_storage: bpy.types.Collection | None = None,
    enforce_hierarchy: bool = False,
    whole_hierarchy: bool = False,
) -> Outcome[None]:
    """Rebuilds an ID's override hierarchy through `IDOverrideLibrary.resync`."""
    return (
        overridden(block, lambda held: held.resync(scene, view_layer=view_layer, residual_storage=residual_storage, do_hierarchy_enforce=enforce_hierarchy, do_whole_hierarchy=whole_hierarchy))
        .filter_with(bool, lambda _: Fault.of(Reason.ABSENT, block, member="override_library reference"))
        .map(lambda _: None)
    )


def edits(block: bpy.types.ID) -> Outcome[tuple[Descriptor[bpy.types.Property], ...]]:
    """Returns descriptor per property the ID's library override edits."""
    return overridden(block, lambda held: tuple(held.properties)).bind(
        lambda items: accumulated(parsed_path(item.rna_path).bind(lambda path: Descriptor.resolve(block, path, bpy.types.Property)) for item in items)
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["OverrideResync", "edits", "overridden", "override_made", "override_resynced"]
