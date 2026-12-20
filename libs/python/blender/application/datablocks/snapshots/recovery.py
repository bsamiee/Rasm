"""Recovery of properties changed by an operation, preserving later edits."""

from collections import defaultdict
from collections.abc import Callable
from functools import partial
from itertools import chain, starmap

from expression import Ok, Some
from expression.collections import seq
import msgspec

from rasm.datablocks.ids.marks import Key
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import Native, RnaPath
from rasm.datablocks.snapshots.assignments import Applied
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.restoration import BeforeAfter, native, NativeTree, NativeValue, persisted, StoredTree
from rasm.datablocks.snapshots.storage import Host, Stored
from rasm.records.faults import accumulated, joined, Outcome, paired
from rasm.records.trees import merge, transfer, Tree

# --- [MODELS] ---------------------------------------------------------------------------


class Recovery[T](msgspec.Struct, frozen=True, kw_only=True):
    """Stored values the members an operation writes held before and after it, restored where live values still match after."""

    stored: Stored[T]
    before_after_of: Callable[[T], BeforeAfter]

    @staticmethod
    def before_after(namespace: str, key: Key, /) -> "Recovery[BeforeAfter]":
        """Returns recovery holding unwrapped before and after records under the namespace's stable property identifier."""
        return Recovery(stored=Stored.keyed(namespace, key, msgspec.msgpack.Decoder(BeforeAfter)), before_after_of=lambda ends: ends)

    def recorded(self, holder: Host, writes: tuple[tuple[Native, Snapshot], ...], held: Callable[[BeforeAfter], T]) -> Outcome[tuple[Applied, ...]]:
        """Stores the written members' live values, applies each snapshot, then stores both ends."""
        if not writes:
            return Ok(())

        grouped: defaultdict[Native, list[Descriptor]] = defaultdict(list)
        seq.iter(lambda row: grouped[row[0]].extend(row[1].selection(row[0])))(writes)
        selections = tuple((owner, Some(tuple(members))) for owner, members in grouped.items())

        def captured() -> Outcome[NativeTree]:
            return accumulated(starmap(native, selections)).map(Tree[NativeValue, RnaPath, RnaPath].joined)

        def receipt(before: StoredTree, after: StoredTree | None = None) -> Outcome[None]:
            return self.stored.write(holder, held(BeforeAfter(before=before, after=after)))

        def applied(before: StoredTree, current: NativeTree, prior: NativeTree | None, _: None) -> Outcome[tuple[Applied, ...]]:
            outcomes = tuple(snapshot.apply(owner) for owner, snapshot in writes)
            latest = captured().map(partial(extended, current, prior))
            complete = latest.bind(persisted).bind(partial(receipt, before))
            return paired(accumulated(outcome.outcome for outcome in outcomes), complete).map(lambda _: outcomes)

        def staged(current: NativeTree, previous: tuple[NativeTree, NativeTree] | None) -> Outcome[tuple[Applied, ...]]:
            before, after = (current, None) if previous is None else (current.merged(previous[0]), previous[1])
            return persisted(before).bind(lambda stored: receipt(stored).bind(partial(applied, stored, current, after)))

        current = captured()
        prior = self.stored.read(holder).bind(lambda kept: kept.map(self.before_after_of).map(lambda ends: ends.decoded(holder, self.stored.name)).default_value(Ok(None)))
        return joined(staged, current, prior)

    def reverted(self, holder: Host) -> Outcome[bool]:
        """Restores members still at their after values, every before value of a record never completed, then removes the record."""

        def restored(kept: T) -> Outcome[bool]:
            return self.before_after_of(kept).restored().bind(lambda _: self.stored.removed(holder))

        return self.stored.read(holder).bind(lambda found: found.map(restored).default_value(Ok(False)))


def extended(current: NativeTree, prior: NativeTree | None, latest: NativeTree, /) -> NativeTree:
    """Adds just this operation's edits to the values earlier writes left behind."""
    return latest if prior is None else prior.merged(merge(current, chain(transfer(current, prior), transfer(current, latest))))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Recovery"]
