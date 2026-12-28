"""Undo steps held on an `ExitStack` until the operation they belong to succeeds, and marks that hold for a scope."""

from collections import Counter
from collections.abc import Callable, Generator, Hashable
from contextlib import contextmanager, ExitStack

from expression import Error, Ok

from rasm.records.faults import Outcome

# --- [OPERATIONS] -----------------------------------------------------------------------


def commit[T](result: Outcome[T], rollback: ExitStack, scope: ExitStack | None = None) -> Outcome[T]:
    """Hands the undo steps of a success to an outer scope, or drops them without one. A failure leaves them to run when `rollback` closes."""

    def committed(value: T) -> T:
        held = rollback.pop_all()
        if scope is not None:
            scope.enter_context(held)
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


@contextmanager
def marked[K: Hashable](marks: Counter[K], /, *keys: K) -> Generator[None]:
    """Marks keys for the scope, for every thread to see, as a host calls back on the one that works. Scopes over the same keys end in any order."""
    marks.update(keys)
    try:
        yield
    finally:
        marks.subtract(keys)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["commit", "marked", "remove_on_exit", "unwrap"]
