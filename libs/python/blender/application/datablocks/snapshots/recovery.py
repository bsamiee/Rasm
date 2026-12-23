"""Recovery of properties changed by an operation, preserving later edits."""

from collections import defaultdict
from collections.abc import Callable
from contextlib import ExitStack
from functools import partial, reduce
from itertools import chain, starmap

from expression import Ok, Option, Some
from expression.collections import seq
import msgspec

from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.edits import restored
from rasm.datablocks.rna.paths import Native
from rasm.datablocks.snapshots.assignments import Applied
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.restoration import BeforeAfter, native, NativeTree, persisted, restore_values, StoredTree
from rasm.datablocks.snapshots.storage import Host, Stored
from rasm.records.faults import accumulated, joined, Outcome, paired
from rasm.records.trees import merge, transfer, Tree

# --- [TYPES] ----------------------------------------------------------------------------


class Recovery[T](msgspec.Struct, frozen=True, kw_only=True):
    """Stored values the members an operation writes held before and after it, restored where live values still match after."""

    stored: Stored[T]
    before_after_of: Callable[[T], BeforeAfter]

    @staticmethod
    def before_after(namespace: str, key: Key, /) -> "Recovery[BeforeAfter]":
        """Returns recovery holding unwrapped before and after records under the namespace's stable property identifier."""
        return Recovery(stored=Stored.keyed(namespace, key, msgspec.msgpack.Decoder(BeforeAfter)), before_after_of=lambda ends: ends)

    def recorded(
        self, holder: Host, writes: tuple[tuple[Native, Snapshot], ...], held: Callable[[BeforeAfter], T], *, scope: ExitStack | None = None, report: Callable[[Outcome[None]], None] = restored
    ) -> Outcome[tuple[Applied, ...]]:
        """Records and applies snapshots. A scope restores the live values and prior receipt."""
        if not writes:
            return Ok(())

        grouped: defaultdict[Native, list[Descriptor]] = defaultdict(list)
        seq.iter(lambda row: grouped[row[0]].extend(row[1].selection(row[0])))(writes)
        selections = tuple((owner, Some(tuple(dict.fromkeys(members)))) for owner, members in grouped.items())

        def captured() -> Outcome[NativeTree]:
            return accumulated(starmap(native, selections)).map(lambda trees: reduce(Tree.merged, trees))

        def receipt(before: StoredTree, after: StoredTree | None = None) -> Outcome[None]:
            return self.stored.write(holder, held(BeforeAfter(before=before, after=after)))

        def staged(current: NativeTree, prior: Option[T]) -> Outcome[tuple[Applied, ...]]:
            def apply(before: StoredTree, previous: NativeTree | None, _: None) -> Outcome[tuple[Applied, ...]]:
                if scope is not None:
                    scope.callback(self._compensated, holder, prior, current, report)
                outcomes = tuple(snapshot.apply(owner) for owner, snapshot in writes)
                complete = captured().map(partial(extended, current, previous)).bind(persisted).bind(partial(receipt, before))
                return paired(accumulated(outcome.outcome for outcome in outcomes), complete).map(lambda _: outcomes)

            def written(previous: tuple[NativeTree, NativeTree] | None) -> Outcome[tuple[Applied, ...]]:
                before, after = (current, None) if previous is None else (current.merged(previous[0]), previous[1])
                return persisted(before).bind(lambda stored: receipt(stored).bind(partial(apply, stored, after)))

            return prior.map(lambda record: self.before_after_of(record).decoded(holder, self.stored.name)).default_value(Ok(None)).bind(written)

        return joined(staged, captured(), self.stored.read(holder))

    def reverted(self, holder: Host, *, scope: ExitStack | None = None, report: Callable[[Outcome[None]], None] = restored) -> Outcome[bool]:
        """Restores matching values, with a scope to undo the restoration and receipt removal."""

        def reverted(found: Option[T]) -> Outcome[bool]:
            def register(values: NativeTree) -> None:
                if scope is not None:
                    scope.callback(self._compensated, holder, found, values, report)

            return found.map(lambda record: self.before_after_of(record).restored(before_write=register).bind(lambda _: self.stored.removed(holder))).default_value(Ok(False))

        return self.stored.read(holder).bind(reverted)

    def _compensated(self, holder: Host, prior: Option[T], values: NativeTree, report: Callable[[Outcome[None]], None], /) -> None:
        receipt = prior.map(partial(self.stored.write, holder)).default_with(lambda: self.stored.removed(holder).map(lambda _: None))
        report(paired(receipt, restore_values(values)).map(lambda _: None))


# --- [OPERATIONS] -----------------------------------------------------------------------


def extended(current: NativeTree, prior: NativeTree | None, latest: NativeTree, /) -> NativeTree:
    """Adds just this operation's edits to the values earlier writes left behind."""
    return latest if prior is None else prior.merged(merge(current, chain(transfer(current, prior), transfer(current, latest))))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Recovery"]
