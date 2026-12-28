"""Edits any tool can take back later and in any order, from one record every extension keeps in the file."""

from collections.abc import Callable, Collection, Generator, Iterable, Mapping
from contextlib import contextmanager, ExitStack
import copy
from enum import auto, IntEnum
from functools import cache, partial
from itertools import starmap
from types import MappingProxyType, NoneType
from typing import Final, overload, TypeGuard

import bpy
from expression import Error, NOTHING, Ok, Option, Some
import msgspec

from rasm.datablocks.animation import held_curves, held_data, held_drivers
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.ownership import Ownership, Persistence, property_identifier
from rasm.datablocks.ids.references import embedding, IdReference
from rasm.datablocks.rna.contents import Address, anchor, Held, held_at, Items, replaced
from rasm.datablocks.rna.descriptors import member_at
from rasm.datablocks.rna.paths import joined
from rasm.datablocks.rna.structs import path_from_id, RnaOwner, struct_at
from rasm.datablocks.rna.values import Assignable, scalar_value
from rasm.datablocks.rna.writes import noting, put, traced, WriteReport
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.records.faults import accumulated, combined, converted_value, Outcome, typed
from rasm.records.fields import Identifier
from rasm.records.iterables import grouped
from rasm.records.transactions import unwrap

# --- [TYPES] ----------------------------------------------------------------------------

type Holder = bpy.types.ID | bpy.types.ViewLayer
type Edit = tuple[str, bpy.types.ID | None, str]
type Row = tuple[Edit, object, object, Origin, bool]
type LinkedMember = tuple[IdReference[bpy.types.ID], str]


class Origin(IntEnum):
    """What a member held before a change: a value of its own, the one its library gives an override, or a data-block."""

    OWN = auto()
    LIBRARY = auto()
    BLOCK = auto()

    @classmethod
    def of(cls, at: Address, value: Held, /) -> "Origin":
        """Returns where the value a member holds comes from."""
        return cls.BLOCK if isinstance(value, bpy.types.ID) else cls.LIBRARY if library_value(*at) == Some(value) else cls.OWN


class Change(msgspec.Struct, frozen=True):
    """What an edit wrote over a member, or what Blender reset beside it, with what the member held before and after."""

    edit: Edit
    before: Held
    after: Held
    origin: Origin
    reset: bool

    def undone(self, held: Held, /) -> Held:
        """Returns what a value is without this change. What someone changed since stays, element by element in an array the edit wrote."""
        return self.chosen(held, self.before, held)

    def redone(self, held: Held, /) -> Held:
        """Returns what a value is with this change made again. What someone changed since stays, as it does in `undone`."""
        return copy.replace(self, before=self.after, after=self.before).undone(held)

    def on(self, under: "Change", /) -> "Change":
        """Returns the change as it rests on what another one beneath it rested on."""
        before = under.undone(self.before)
        origin = self.origin if before == self.before else under.origin if self.before == under.after else Origin.OWN
        return copy.replace(self, before=before, origin=origin)

    def chosen(self, held: Held, same: Held, other: Held, /) -> Held:
        """Returns `same` where a value is as the change left it and `other` elsewhere."""
        match held, self.after, same, other:
            case tuple(now), tuple(after), tuple(first), tuple(second) if len(now) == len(after) == len(first) == len(second) and not self.reset:
                return tuple(scalar_value(one if value == left else two) for value, left, one, two in zip(now, after, first, second, strict=True))
            case _:
                return same if held == self.after else other


class Ledger(msgspec.Struct, frozen=True):
    """Changes of each member in the order they were made, each resting on the one before, and the edits they belong to with the record each caller keeps.

    `passing` are the edits of work that goes on, which end with the session at the latest.
    """

    members: Mapping[Address, tuple[Change, ...]] = MappingProxyType({})
    edits: Mapping[Edit, object] = MappingProxyType({})
    passing: frozenset[Edit] = frozenset()

    def without(self, gone: Collection[Edit], /) -> tuple["Ledger", Mapping[Address, Change]]:
        """Takes edits out.

        Returns:
            The edits that stay, and for each member no later change covers, the change its live value loses.
        """
        split = {at: parted(changes, gone) for at, changes in self.members.items()}
        edits = {edit: detail for edit, detail in self.edits.items() if edit not in gone}
        left = Ledger(members={at: kept for at, (kept, _) in split.items() if kept}, edits=edits, passing=self.passing.intersection(edits))
        return left, {at: lost for at, (_, lost) in split.items() if lost is not None}

    def under(self, live: Mapping[Address, Held], /) -> "Ledger":
        """Lets what someone changed over the last change of a member stand over the earlier ones too, as one of them can have left the same value."""

        def covered(at: Address, changes: tuple[Change, ...]) -> tuple[Change, ...]:
            found = ((change, changes[-1].chosen(live[at], change.before, change.after)) for change in changes)
            return tuple(change if before == change.before else copy.replace(change, before=before, origin=Origin.OWN) for change, before in found)

        return copy.replace(self, members={at: covered(at, changes) if at in live else changes for at, changes in self.members.items()})

    def stacked(self, edit: Edit, changes: Mapping[Address, Change], detail: object, /) -> "Ledger":
        """Puts changes of an edit on top. A member it changed before keeps what it held then, unless another change lies between."""

        def topped(at: Address, change: Change) -> tuple[Change, ...]:
            kept, lost = parted(self.members.get(at, ()), {edit})
            return (*kept, change if lost is None else change.on(lost))

        members = dict(self.members) | {at: topped(at, change) for at, change in changes.items()}
        return copy.replace(self, members=members, edits={edit: None} | dict(self.edits) | ({} if detail is None else {edit: detail}))


class Stored(msgspec.Struct, frozen=True, array_like=True):
    """Ledger as the file holds it. A data-block removed since reads as None."""

    members: tuple[tuple[bpy.types.ID | None, str, tuple[Row, ...]], ...] = ()
    edits: tuple[tuple[Edit, object], ...] = ()
    passing: tuple[Edit, ...] = ()


# --- [VALUES] ---------------------------------------------------------------------------

NAMESPACE: Final = "datablocks"
STORE: Final = Ownership(kind=bpy.types.Collection, key="revertible_edits", persistence=Persistence.FAKE_USER)
RECORD: Final = RecordProperty(name="ledger", decoder=msgspec.msgpack.Decoder(Stored))

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [EDITS]


class RevertibleEdit[T = None](msgspec.Struct, frozen=True, kw_only=True):
    """Values written over what a file holds until the tool that wrote them takes them back.

    Every extension keeps its edits in one record of the file. Edits of one member come off in any order, in this session or a later one, and what someone changed since stays.
    A holder tells the edits of one name apart. An edit whose holder is gone comes off with the next one taken back.
    """

    name: str
    form: type[T]

    @overload
    @staticmethod
    def of(namespace: str, key: Identifier, /) -> "RevertibleEdit[None]": ...
    @overload
    @staticmethod
    def of[D](namespace: str, key: Identifier, detail: type[D], /) -> "RevertibleEdit[D]": ...
    @staticmethod
    def of(namespace: str, key: Identifier, detail: type[object] = NoneType, /) -> "RevertibleEdit[object]":
        """Names an edit within a namespace, with the type of a record to keep beside it when one is given."""
        return RevertibleEdit(name=property_identifier(namespace, key), form=detail)

    def pending(self, holder: Holder, /) -> Outcome[bool]:
        """Whether the holder has an edit not yet taken back."""
        return ledger().map(lambda held: self.made(holder) in held.edits)

    def detail(self, holder: Holder, /) -> Outcome[Option[T]]:
        """Returns the record a caller kept with a pending edit."""

        def read(held: Ledger) -> Outcome[Option[T]]:
            kept = held.edits.get(self.made(holder))
            return Ok(NOTHING) if kept is None else converted_value(self.form, self.name, kept).map(Some)

        return ledger().bind(read)

    def made(self, holder: Holder, /) -> Edit:
        """Tells the edit of a holder from those of others."""
        return self.name, holder.id_data, path_from_id(holder).default_value("")

    def apply(
        self, holder: Holder, writes: Iterable[tuple[RnaOwner, Snapshot]], /, *, detail: T | None = None, scope: ExitStack | None = None, report: Callable[[Outcome[None]], object] = unwrap
    ) -> Outcome[WriteReport]:
        """Writes each snapshot to its owner, or nothing when Blender refuses one of their values.

        A second edit of one name and holder adds to the first, and both come off together. A scope takes this edit alone back when it closes, handing `report` the outcome.

        Returns:
            What the edit changed by full data path, paths an owner lacks under `skipped`.
        """
        rows, edit = tuple(writes), self.made(holder)

        def applied(held: Ledger) -> Outcome[WriteReport]:
            chosen = canonical({at: value for owner, snapshot in rows for at, value in replaced(owner, snapshot.values).items()})
            before = chosen.copy()

            def write(owner: RnaOwner, snapshot: Snapshot) -> WriteReport:
                answer, moved = traced(owner, snapshot.values)
                before.update((at, value) for at, value in canonical(moved).items() if at not in before)
                return answer.beneath(repr(owner))

            with ExitStack() as interrupted:
                interrupted.callback(put_back, held, before)
                done = WriteReport.join(starmap(write, rows))
                interrupted.pop_all()
            changes = {at: Change(edit, value, after, Origin.of(at, value), reset=at not in chosen) for at, value in before.items() for after in held_at(*at).to_list()}
            match combined(done.outcome, keep(held.under(before).stacked(edit, changes, detail))).outcome, scope:
                case Error(faults), _:
                    return Error((faults[0], *faults[1:], *put_back(held, before).swap().default_value(())))
                case _, ExitStack() as rollback:
                    stands = ledger()
                    rollback.callback(lambda: report(put_back(held, before) if ledger() == stands else ledger().bind(lambda now: withdrawn(now, {edit})).map(lambda _: None)))
                case _:
                    pass
            return Ok(done)

        def held_by(owner: RnaOwner) -> Outcome[bpy.types.ID]:
            return bpy_call(owner, lambda: owner.id_data).bind(partial(typed, bpy.types.ID, owner))

        fitting = accumulated(combined(snapshot.fits(owner), held_by(owner)).outcome for owner, snapshot in rows)
        return fitting.bind(lambda _: ledger().bind(applied)) if rows or detail is not None else Ok(WriteReport())

    def revert(self, holder: Holder, /, *, scope: ExitStack | None = None, report: Callable[[Outcome[None]], object] = unwrap) -> Outcome[WriteReport | None]:
        """Takes the edit back, None without one. Each member returns to what the edits still there hold it at, or to what it held before them all.

        A refused value keeps the edit, so it can be taken back again.

        Returns:
            What went back by full data path, with what someone changed since under `kept`, and under `skipped` what is gone or can no longer hold its value.
        """
        edit = self.made(holder)

        def reverted(held: Ledger) -> Outcome[WriteReport | None]:
            gone = {other for other in held.edits if other == edit or other[1] is None or struct_at(other[1], other[2]).is_none()}
            return withdrawn(held, gone, scope=scope, report=report) if gone else Ok(None)

        return ledger().bind(reverted)


def passing[T](holder: Holder, change: Callable[[], Outcome[T]], /, *, scope: ExitStack, report: Callable[[Outcome[None]], object] = unwrap) -> Outcome[T]:
    """Makes changes the scope takes back, and has the record know of them until then, for work that goes on while people do.

    A file saved meanwhile holds them, and so does an undo step that somebody's edit stores. As either comes back, `settle_edits` takes them out of it.

    Returns:
        What the changes return, or their faults.
    """
    edit: Edit = "passing", holder.id_data, path_from_id(holder).default_value("")

    def made(earlier: Ledger) -> Outcome[T]:
        with noting() as before:
            answer = change()
        return answer.bind(partial(recorded, earlier, canonical(before)))

    def recorded(earlier: Ledger, before: Mapping[Address, Held], value: T) -> Outcome[T]:
        changes = {at: Change(edit, prior, after, Origin.of(at, prior), reset=False) for at, prior in before.items() for after in held_at(*at).to_list() if after != prior}
        scope.callback(lambda: report(ledger().bind(lambda held: keep(held.without({edit})[0]))))
        return ledger().bind(lambda held: keep(copy.replace(held.stacked(edit, changes, None), passing=held.passing | {edit} | (held.edits.keys() - earlier.edits.keys())))).map(lambda _: value)

    return ledger().bind(made)


def withdrawn(held: Ledger, gone: Collection[Edit], /, *, scope: ExitStack | None = None, report: Callable[[Outcome[None]], object] = unwrap) -> Outcome[WriteReport]:
    """Takes edits out of the file, each member returning to what those that stay hold it at. A refused value leaves the record as it was."""
    live = {at: value for at, changes in held.members.items() if any(change.edit in gone for change in changes) for value in held_at(*at).to_list()}
    _, found = held.without(gone)
    left, released = held.under(live).without(gone)
    wanted = {at: change.undone(live[at]) for at, change in released.items() if at in live}
    computed = {at: animated(*at) for at in live}
    if scope is not None:
        scope.callback(lambda: report(put_back(held, live)))
    done = put({at: value for at, value in wanted.items() if value != live[at]})
    for block in dict.fromkeys(block for (block, _), elements in computed.items() if elements and isinstance(block, bpy.types.ID)):
        block.update_tag(refresh={"TIME"})
        block.update_tag()
    kept = (at for at, change in found.items() if not change.reset and at in live and changed_since(change, live[at], computed[at]))
    lost = (at for at, change in released.items() if at not in live or (change.origin is Origin.BLOCK and change.before is None))
    answer = copy.replace(done, kept=tuple(map(full_path, kept)), skipped=(*done.skipped, *map(full_path, lost)))
    return done.outcome.bind(lambda _: keep(left)).map(lambda _: answer)


# --- [LEDGER]


def ledger() -> Outcome[Ledger]:
    """Reads the edits of the file. Removed data-blocks leave it, and a value an override took from its library is what the library holds now."""

    def change(at: Address, row: Row, /) -> tuple[Address, Change]:
        edit, before, after, origin, reset = row
        held = decoded(before)
        return at, Change(edit, library_value(*at).default_value(held) if origin is Origin.LIBRARY else held, decoded(after), origin, reset)

    def read(stored: Stored) -> Ledger:
        return Ledger(
            members=grouped(change((block, path), row) for block, path, rows in stored.members if block is not None for row in rows), edits=dict(stored.edits), passing=frozenset(stored.passing)
        )

    return STORE.find(NAMESPACE).map(RECORD.read).default_value(Ok(NOTHING)).map(lambda held: held.map(read).default_with(Ledger))


def keep(held: Ledger, /) -> Outcome[None]:
    """Writes the edits of the file to a hidden collection, which goes with the last one."""
    if not held.edits:
        return STORE.remove(NAMESPACE).map(lambda _: None)
    members = tuple(
        (block, path, tuple((change.edit, change.before, change.after, change.origin, change.reset) for change in changes))
        for (block, path), changes in held.members.items()
        if isinstance(block, bpy.types.ID)
    )
    stored = Stored(members=members, edits=tuple(held.edits.items()), passing=tuple(held.passing))
    return STORE.acquire(NAMESPACE, lambda: bpy_call(STORE, bpy.data.collections.new, f".{STORE.key}"), fill=lambda store: RECORD.write(store, stored).map(lambda _: store)).map(lambda _: None)


def put_back(held: Ledger, values: Mapping[Address, Held], /) -> Outcome[None]:
    """Returns the file to earlier edits and the values under them."""
    return combined(keep(held), put(values).outcome).map(lambda *_: None)


def parted(changes: tuple[Change, ...], gone: Collection[Edit], /) -> tuple[tuple[Change, ...], Change | None]:
    """Splits the changes of a member into those that stay, each resting on what the ones taken from beneath it rested on, and the one its live value loses."""
    kept: tuple[Change, ...] = ()
    lost: Change | None = None
    for change in changes:
        rested = change if lost is None else change.on(lost)
        kept, lost = (kept, rested) if change.edit in gone else ((*kept, rested), None)
    return kept, lost


# --- [SETTLING]


@contextmanager
def settling_edits(report: Callable[[Outcome[None]], object], /) -> Generator[None]:
    """Runs `settle_edits` after each undo, redo and file that opens for the scope, `report` taking the outcome of each."""
    noted: dict[LinkedMember, Change] = {}
    events = bpy.app.handlers

    def note(*_: object) -> None:
        noted.clear()
        report(ledger().map(linked_changes).map(noted.update))

    def settle(*_: object) -> None:
        before = noted.copy()
        noted.clear()
        report(settle_edits(before))

    with ExitStack() as scope:
        for heard in (note, settle):
            events.persistent(heard)
        for event, heard in ((events.undo_pre, note), (events.redo_pre, note), (events.undo_post, settle), (events.redo_post, settle), (events.load_post, settle)):
            event.append(heard)
            scope.callback(event.remove, heard)
        yield


def linked_changes(held: Ledger, /) -> dict[LinkedMember, Change]:
    """Returns what all edits together did to each member of a linked data-block, by names that outlast an undo. One packed into the file goes back with it."""

    def linked(block: RnaOwner) -> TypeGuard[bpy.types.ID]:
        return isinstance(block, bpy.types.ID) and block.library is not None and not block.is_linked_packed

    whole = ((block, path, parted(changes, {change.edit for change in changes})[1]) for (block, path), changes in held.members.items() if linked(block))
    return {(IdReference.of(block), path): copy.replace(change, edit=("", None, "")) for block, path, change in whole if change is not None}


def settle_edits(before: Mapping[LinkedMember, Change] = MappingProxyType({}), /) -> Outcome[None]:
    """Brings a file that came back in step with its record, `before` what the edits did to linked members ahead of an undo, nothing where a file has just opened.

    An undo takes the record back with the file and leaves linked data-blocks as they are, and a file opens with its record over what the libraries hold.
    So a member whose edit is gone goes back to what it held, and one whose edit is there again gets it again. What someone changed since stays.
    Edits of work that went on as the file was saved, or as the undo step was stored, are taken out.

    Returns:
        Nothing, or the faults of a record that cannot be read and of values Blender refused.
    """

    def settled(after: Mapping[LinkedMember, Change]) -> Outcome[None]:
        moved = tuple(at for at in before.keys() | after.keys() if before.get(at) != after.get(at))
        blocks = IdReference.live(reference for reference, _ in moved)

        def restated(at: LinkedMember, held: Held) -> Held:
            gone, back = before.get(at), after.get(at)
            free = held if gone is None else gone.undone(held)
            return free if back is None else back.redone(free)

        live = ((at, (blocks[at[0]], at[1]), held) for at in moved if at[0] in blocks for held in held_at(blocks[at[0]], at[1]).to_list())
        return put({place: value for at, place, held in live if (value := restated(at, held)) != held}).outcome

    def ended(held: Ledger) -> Outcome[None]:
        return withdrawn(held, held.passing).map(lambda _: None) if held.passing else Ok(None)

    return ledger().map(linked_changes).bind(settled).bind(lambda _: ledger()).bind(ended)


# --- [MEMBERS]


def canonical(values: Mapping[Address, Held], /) -> dict[Address, Held]:
    """Names each member by the data-block that holds it, so every tool names it alike, and data embedded in another one by that one."""
    belongs = cache(embedding)

    def named(root: RnaOwner, path: str) -> Address:
        for holder, member in member_at(root, path).to_list():
            block, place = anchor(holder)
            if isinstance(block, bpy.types.ID):
                outer, prop = belongs(block, bpy.data) or (block, None)
                return outer, joined(joined("" if prop is None else prop.identifier, place), member.name)
        return root, path

    return {named(*at): value for at, value in values.items()}


def library_value(block: RnaOwner, path: str, /) -> Option[Held]:
    """Reads what the library of an override holds at a path, Nothing while Blender finds no library and has an empty data-block stand in for it."""
    override = block.override_library if isinstance(block, bpy.types.ID) else None
    return NOTHING if override is None or override.reference is None or override.reference.is_missing else held_at(override.reference, path)


def animated(block: RnaOwner, path: str, /) -> frozenset[int]:
    """Returns the elements of a member an F-curve, a strip or a driver computes, the first one for a member that is a single value."""

    def curves(owner: bpy.types.ID) -> Iterable[bpy.types.FCurve]:
        data = held_data(owner)
        strips = (strip for track in (() if data is None else data.nla_tracks) for strip in track.strips)
        bags = (held_drivers(owner), held_curves(owner), *(held_curves(owner, strip.action_slot) for strip in strips if strip.action_slot is not None))
        return (curve for bag in bags if bag is not None for curve in bag if not curve.mute)

    for holder, member in member_at(block, path).to_list():
        (owner, place), index = anchor(holder), member.array_index.to_optional()
        if isinstance(owner, bpy.types.ID):
            name = joined(place, member.identifier)
            held = frozenset(curve.array_index for curve in curves(owner) if curve.data_path == name)
            return held if index is None else frozenset({0}) if index in held else frozenset()
    return frozenset()


def changed_since(change: Change, held: Held, computed: frozenset[int], /) -> bool:
    """Whether someone gave an element Blender does not compute a value neither the edit nor what was there before it had."""
    match held, change.before, change.after:
        case tuple(now), tuple(before), tuple(after) if len(now) == len(before) == len(after):
            return any(index not in computed and value not in states for index, (value, *states) in enumerate(zip(now, before, after, strict=True)))
        case _, before, after:
            return not computed and before != held != after


def full_path(at: Address, /) -> str:
    """Returns the data path of a member from `bpy.data`."""
    block, path = at
    return joined(repr(block), path)


def decoded(value: object, /) -> Held:
    """Returns a value of the record as a member holds it, as MessagePack hands arrays back as lists and records as mappings."""

    def single(held: object) -> Assignable:
        match held:
            case list(items):
                return tuple(map(scalar_value, items))
            case bpy.types.ID() | bytes() | None:
                return held
            case _:
                return scalar_value(held)

    match value:
        case {"values": dict(items)}:
            return Items({str(path): single(held) for path, held in items.items()})
        case _:
            return single(value)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RevertibleEdit", "passing", "settle_edits", "settling_edits"]
