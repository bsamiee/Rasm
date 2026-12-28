"""Data-blocks copied, built, renamed, packed and removed."""

from collections.abc import Callable
from contextlib import ExitStack
from functools import partial
from typing import Literal

import bpy
from expression import Error, Ok, option
from expression.extra.result import catch

from rasm.datablocks.errors import BlenderReason
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.transactions import commit

# --- [OPERATIONS] -----------------------------------------------------------------------


def copy_id[T: bpy.types.ID](block: T, /) -> Outcome[T]:
    """Copies a Blender data-block, returning an absent fault when Blender refuses a copy."""
    return option.of_optional(block.copy()).to_result_with(lambda: Fault.of(Reason.ABSENT, block, member=block.copy.__name__))


def build_id[B: bpy.types.ID, T](made: Outcome[B], fill: Callable[[B], Outcome[T]], scope: ExitStack | None = None, *, data: bpy.types.BlendData | None = None) -> Outcome[T]:
    """Fills new data-block, removing it when fill fails or when given scope unwinds."""

    def filled(block: B) -> Outcome[T]:
        with ExitStack() as rollback:
            rollback.callback(remove_ids, (block,), data=data)
            return commit(fill(block), rollback, scope)

    return made.bind(filled)


def remove_ids(blocks: tuple[bpy.types.ID, ...], *, data: bpy.types.BlendData | None = None) -> Outcome[int]:
    """Returns the count of data-blocks it removed together, a fault before any goes when an undo or a file load has freed one, as Blender crashes on a freed one."""
    try:
        present = {block.session_uid: block for block in blocks}
        if present:
            (bpy.data if data is None else data).batch_remove(ids=tuple(present.values()))
        return Ok(len(present))
    except (ReferenceError, RuntimeError) as error:
        return Error(Fault.of(BlenderReason.REFUSED, blocks, error))


def rename_id(
    block: bpy.types.ID, name: str, /, *, mode: Literal["NEVER", "ALWAYS", "SAME_ROOT"] = "NEVER"
) -> Outcome[Literal["UNCHANGED", "UNCHANGED_COLLISION", "RENAMED_NO_COLLISION", "RENAMED_COLLISION_ADJUSTED", "RENAMED_COLLISION_FORCED"]]:
    """Renames an ID using `ID.rename(..., mode=...)`, returning the host collision status."""
    return catch(block.rename, exception=RuntimeError)(name, mode=mode).map_error(partial(Fault.of, BlenderReason.REFUSED, block))


def pack_linked_id(root: bpy.types.ID, /) -> Outcome[bpy.types.ID]:
    """Packs a linked ID and its linked dependency hierarchy in place via `bpy.data.pack_linked_ids_hierarchy`."""
    return (
        catch(bpy.data.pack_linked_ids_hierarchy, exception=RuntimeError)(root)
        .map_error(partial(Fault.of, BlenderReason.REFUSED, root))
        .bind(lambda packed: option.of_optional(packed).to_result_with(lambda: Fault.of(Reason.ABSENT, root, member="pack_linked_ids_hierarchy")))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["build_id", "copy_id", "pack_linked_id", "remove_ids", "rename_id"]
