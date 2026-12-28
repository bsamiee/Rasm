"""Data-blocks copied, built and removed."""

from collections.abc import Callable, Iterator
from contextlib import ExitStack

import bpy
from expression import Error, Ok, option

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
    """Removes data-blocks together, the root of an override hierarchy with all that Blender made for it.

    An undo or a file load frees data-blocks, and Blender crashes on a freed one. One among the blocks is a fault before any goes.

    Returns:
        How many went.
    """
    database = bpy.data if data is None else data
    try:
        present = {block.session_uid: block for block in blocks}
        present |= {member.session_uid: member for member in hierarchy_members(tuple(present.values()), database)}
        if present:
            database.batch_remove(ids=tuple(present.values()))
        return Ok(len(present))
    except (ReferenceError, RuntimeError) as error:
        return Error(Fault.of(BlenderReason.REFUSED, blocks, error))


def hierarchy_members(blocks: tuple[bpy.types.ID, ...], data: bpy.types.BlendData, /) -> Iterator[bpy.types.ID]:
    """Yields the overrides below each block that is the root of a hierarchy, itself among them."""
    roots = frozenset(block for block in blocks if block.library is None and (override := block.override_library) is not None and override.hierarchy_root == block)
    return (member for member in (data.all_ids if roots else ()) if (override := member.override_library) is not None and override.hierarchy_root in roots)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["build_id", "copy_id", "remove_ids"]
