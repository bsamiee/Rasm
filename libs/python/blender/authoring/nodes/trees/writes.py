"""Reversible writes to native node tree members."""

from collections.abc import Callable, Iterable
from contextlib import ExitStack

from rasm.datablocks.rna.paths import RnaPath, Struct
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import written
from rasm.records.faults import completed, Outcome

# --- [OPERATIONS] -----------------------------------------------------------------------


def applied_changes(changes: Iterable[Outcome[bool]], /) -> Outcome[bool]:
    """Report whether any member changed after all edits succeed."""
    return completed(changes).map(any)


def written_member(rollback: ExitStack, holder: Callable[[], Outcome[Struct]], path: RnaPath, value: Value | Struct, /) -> Outcome[bool]:
    """Write a member and restore its prior value on rollback, resolving its owner again."""

    def retained(previous: Value | Struct) -> None:
        rollback.callback(lambda: holder().bind(lambda live: written(live, path, previous)))

    return holder().bind(lambda live: written(live, path, value)).map(lambda previous: previous.map(retained).is_some())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["written_member"]
