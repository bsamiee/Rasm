"""Copy, disposal, and rollback scopes for native Blender data."""

from collections.abc import Callable
from contextlib import ExitStack
from functools import partial

import bpy
from expression import NOTHING, Ok, Option, option
from expression.collections import seq
from expression.extra.result import catch

from rasm.datablocks.errors import HostReason
from rasm.records.faults import Fault, Outcome, Reason

# --- [OPERATIONS] -----------------------------------------------------------------------


def copied_block[T: bpy.types.ID](block: T, /) -> Outcome[T]:
    """Copies a Blender data-block, returning an absent fault when Blender refuses a copy."""
    return option.of_optional(block.copy()).to_result_with(lambda: Fault.of(Reason.ABSENT, block, member=block.copy.__name__))


def retained[T](result: Outcome[T], rollback: ExitStack, scope: Option[ExitStack] = NOTHING) -> Outcome[T]:
    """Moves rollback callbacks into scope on success, dropping them without scope."""

    def committed(value: T) -> T:
        held = rollback.pop_all()
        seq.iter(lambda outer: outer.enter_context(held))(scope.to_list())
        return value

    return result.map(committed)


def kept_block[B: bpy.types.ID, T](made: Outcome[B], fill: Callable[[B], Outcome[T]], scope: Option[ExitStack] = NOTHING, *, data: bpy.types.BlendData | None = None) -> Outcome[T]:
    """Fills new data-block, removing it when fill fails or when given scope unwinds."""

    def filled(block: B) -> Outcome[T]:
        with ExitStack() as rollback:
            rollback.callback((bpy.data if data is None else data).batch_remove, ids=(block,))
            return retained(fill(block), rollback, scope)

    return made.bind(filled)


def tracked[T](scope: ExitStack, removed: Callable[[T], object], made: Outcome[T], /) -> Outcome[T]:
    """Holds the removal of a made item on scope, so the scope's unwind takes it back."""

    def registered(item: T) -> T:
        scope.callback(removed, item)
        return item

    return made.map(registered)


def released(blocks: tuple[bpy.types.ID, ...], *, data: bpy.types.BlendData | None = None) -> Outcome[int]:
    """Removes blocks in one `batch_remove`, returning their count."""
    return (
        (catch((bpy.data if data is None else data).batch_remove, exception=RuntimeError)(ids=blocks) if blocks else Ok(None))
        .map(lambda _: len(blocks))
        .map_error(partial(Fault.of, HostReason.REFUSED, blocks))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["copied_block", "kept_block", "released", "retained", "tracked"]
