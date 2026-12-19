"""Recovery of properties changed by an operation, preserving later edits."""

from collections import defaultdict
from collections.abc import Callable

from expression import NOTHING, Ok, Option, Some
from expression.collections import seq
import msgspec

from rasm.records.faults import accumulated, joined, Outcome, paired
from rasm.records.trees import merge, transfer, Tree

from ..data.lifecycle.identity import Identity, Key
from ..data.rna.descriptors import Descriptor
from ..data.rna.paths import Native, RnaPath
from ..data.rna.restoration import BeforeAfter, native, NativeTree, NativeValue, persisted
from ..data.rna.snapshots import Applied, Snapshot
from .storage import Host, Stored

# --- [MODELS] ---------------------------------------------------------------------------


class Recovery[T](msgspec.Struct, frozen=True, kw_only=True):
    """Stored values the members an operation writes held before and after it, restored where live values still match after."""

    stored: Stored[T]
    before_after_of: Callable[[T], BeforeAfter]

    @staticmethod
    def before_after(identity: Identity, key: Key) -> "Recovery[BeforeAfter]":
        """Returns recovery holding unwrapped before and after records under the extension's identifier of key."""
        return Recovery(stored=Stored.keyed(identity, key, msgspec.msgpack.Decoder(BeforeAfter)), before_after_of=lambda ends: ends)

    def recorded(self, holder: Host, writes: tuple[tuple[Native, Snapshot], ...], held: Callable[[BeforeAfter], T]) -> Outcome[tuple[Applied, ...]]:
        """Stores the written members' live values, applies each snapshot, then stores both ends."""
        selections: defaultdict[Native, list[Descriptor]] = defaultdict(list)
        seq.iter(lambda row: selections[row[0]].extend(row[1].selection(row[0])))(writes)

        def decode_prior(kept: Option[T]) -> Outcome[Option[tuple[NativeTree, NativeTree]]]:
            return kept.map(lambda entry: self.before_after_of(entry).decoded(holder, self.stored.name).map(Some)).default_value(Ok(NOTHING))

        def captured() -> Outcome[NativeTree]:
            return accumulated(native(owner, Some(tuple(selection))) for owner, selection in selections.items()).map(Tree[NativeValue, RnaPath, RnaPath].joined)

        def written_ends(current: NativeTree, prior_ends: Option[tuple[NativeTree, NativeTree]]) -> Outcome[tuple[Applied, ...]]:
            before = prior_ends.map(lambda ends: current.merged(ends[0])).default_value(current)

            def stored(span: BeforeAfter) -> Outcome[None]:
                return self.stored.write(holder, held(span))

            def changed(provisional: BeforeAfter) -> Outcome[tuple[Applied, ...]]:
                def apply(_: None) -> Outcome[tuple[Applied, ...]]:
                    applied = tuple(snapshot.apply(owner) for owner, snapshot in writes)
                    after = captured().map(
                        lambda latest: prior_ends.map(lambda ends: ends[1].merged(merge(merge(current, transfer(current, ends[1])), transfer(current, latest)))).default_value(latest)
                    )
                    complete = after.bind(persisted).bind(lambda values: stored(msgspec.structs.replace(provisional, after=values)))
                    return paired(accumulated(outcome.outcome for outcome in applied), complete).map(lambda _: applied)

                return stored(provisional).bind(apply)

            return persisted(before).map(lambda tree: BeforeAfter(before=tree)).bind(changed)

        return Ok(()) if not writes else joined(written_ends, captured(), self.stored.read(holder).bind(decode_prior))

    def reverted(self, holder: Host) -> Outcome[bool]:
        """Restores members still at their after values, every before value of a record never completed, then removes the record."""

        def restored(kept: T) -> Outcome[bool]:
            return self.before_after_of(kept).restored().bind(lambda _: self.stored.removed(holder))

        return self.stored.read(holder).bind(lambda found: found.map(restored).default_value(Ok(False)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Recovery"]
