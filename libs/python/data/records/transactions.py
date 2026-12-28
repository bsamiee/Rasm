"""Undo steps held on an `ExitStack` until the operation they belong to succeeds."""

from collections.abc import Callable
from contextlib import ExitStack

from expression import Error, NOTHING, Ok, Option
from expression.collections import seq

from rasm.records.faults import Outcome

# --- [OPERATIONS] -----------------------------------------------------------------------


def commit[T](result: Outcome[T], rollback: ExitStack, scope: Option[ExitStack] = NOTHING) -> Outcome[T]:
    """Hands the undo steps of a success to an outer scope, or drops them without one. A failure leaves them to run when `rollback` closes."""

    def committed(value: T) -> T:
        held = rollback.pop_all()
        seq.iter(lambda outer: outer.enter_context(held))(scope.to_list())
        return value

    return result.map(committed)


def remove_on_exit[T](scope: ExitStack, remove: Callable[[T], object], made: Outcome[T], /) -> Outcome[T]:
    """Calls `remove` on a made item when the scope closes."""

    def registered(item: T) -> T:
        scope.callback(remove, item)
        return item

    return made.map(registered)


def unwrap[T](outcome: Outcome[T], /) -> T:
    """Returns the value, raising `RuntimeError` with every fault message where only a raise can report, as in an undo step."""
    match outcome:
        case Ok(value):
            return value
        case Error(faults):
            raise RuntimeError("\n".join(fault.message for fault in faults)) from next((fault.cause for fault in faults if isinstance(fault.cause, BaseException)), None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["commit", "remove_on_exit", "unwrap"]
