"""Edits any tool can take back later and in any order, from one record every extension keeps in the file."""

from collections.abc import Callable, Collection, Iterable, Mapping
from contextlib import ExitStack
import copy
from enum import auto, IntEnum
from functools import cache, partial
from itertools import starmap
from types import NoneType
from typing import Final, overload

import bpy
from expression import Error, NOTHING, Ok, Option, Some
import msgspec

from rasm.datablocks.animation.curves import held_curves, held_drivers
from rasm.datablocks.errors import bpy_call
from rasm.datablocks.ids.ownership import Ownership, Persistence, property_identifier
from rasm.datablocks.ids.references import embedding_id
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import joined
from rasm.datablocks.rna.structs import held_path, RnaOwner, struct_at
from rasm.datablocks.rna.writes import Address, anchor, Held, held_at, member_at, put, replaced, traced, WriteReport
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.records.faults import accumulated, combined, converted_value, Outcome, typed
from rasm.records.fields import Identifier
from rasm.records.transactions import unwrap

# --- [TYPES] ----------------------------------------------------------------------------

type Holder = bpy.types.ID | bpy.types.ViewLayer
type Edit = tuple[str, bpy.types.ID | None, str]


class Origin(IntEnum):
    """What a member held before a change: a value of its own, the one its library gives an override, or a data-block."""

    OWN = auto()
    LIBRARY = auto()
    BLOCK = auto()

    @classmethod
    def of(cls, at: Address, value: Held, /) -> "Origin":
        """Returns where the value a member holds comes from."""
        return cls.BLOCK if isinstance(value, bpy.types.ID) else cls.LIBRARY if library_value(*at) == Some(value) else cls.OWN


class Change(msgspec.Struct, frozen=True, array_like=True):
    """Member an edit wrote, or one Blender reset beside it, with what it held before and after."""

    edit: Edit
    block: bpy.types.ID | None
    path: str
    before: object
    after: object
    origin: Origin
    reset: bool

    def __post_init__(self) -> None:
        """Reads the arrays MessagePack hands back as lists in the form a member holds them."""
        msgspec.structs.force_setattr(self, "before", frozen(self.before))
        msgspec.structs.force_setattr(self, "after", frozen(self.after))

    @property
    def at(self) -> tuple[bpy.types.ID | None, str]:
        """Member the change is of."""
        return self.block, self.path

    def undone(self, held: object, /) -> object:
        """Returns what a value is without this change. What someone changed since stays, element by element in an array the edit wrote."""
        return self.chosen(held, self.before, held)

    def on(self, under: "Change", /) -> "Change":
        """Returns the change as it rests on what another one beneath it rested on."""
        before = under.undone(self.before)
        origin = self.origin if before == self.before else under.origin if self.before == under.after else Origin.OWN
        return copy.replace(self, before=before, origin=origin)

    def chosen(self, held: object, same: object, other: object, /) -> object:
        """Returns `same` where a value is as the change left it and `other` elsewhere."""
        match held, self.after, same, other:
            case tuple(now), tuple(after), tuple(first), tuple(second) if len(now) == len(after) == len(first) == len(second) and not self.reset:
                return tuple(one if value == left else two for value, left, one, two in zip(now, after, first, second, strict=True))
            case _:
                return same if held == self.after else other


class Ledger(msgspec.Struct, frozen=True, array_like=True):
    """Changes in the order they were made, each resting on the last one of its member, and the edits they belong to with the record each caller keeps."""

    changes: tuple[Change, ...] = ()
    edits: tuple[tuple[Edit, object], ...] = ()

    def without(self, gone: Collection[int], /) -> tuple[tuple[Change, ...], tuple[Change, ...]]:
        """Takes changes out by position, each later one of a member then resting on what the ones beneath it rested on.

        Returns:
            The changes that stay, and for each member no later one covers, the change its live value loses.
        """
        kept: list[Change] = []
        top: dict[tuple[bpy.types.ID | None, str], Change] = {}
        for index, change in enumerate(self.changes):
            under = top.pop(change.at, None)
            rested = change if under is None else change.on(under)
            if index in gone:
                top[change.at] = rested
            else:
                kept.append(rested)
        return tuple(kept), tuple(top.values())

    def under(self, live: Mapping[Address, Held], /) -> "Ledger":
        """Lets what someone changed over the last change of a member stand over the earlier ones too, as one of them can have left the same value."""
        top = {change.at: change for change in self.changes}

        def covered(change: Change) -> Change:
            before = top[change.at].chosen(live[change.at], change.before, change.after) if change.at in live else change.before
            return change if before == change.before else copy.replace(change, before=before, origin=Origin.OWN)

        return copy.replace(self, changes=tuple(map(covered, self.changes)))

    def stacked(self, edit: Edit, changes: tuple[Change, ...], detail: object, /) -> "Ledger":
        """Puts changes of an edit on top. A member it changed before keeps what it held then, unless another change lies between."""
        members = {change.at for change in changes}
        earlier = {index for index, change in enumerate(self.changes) if change.edit == edit and change.at in members}
        edits = {edit: None} | dict(self.edits) | ({} if detail is None else {edit: detail})
        return Ledger(changes=Ledger(changes=(*self.changes, *changes)).without(earlier)[0], edits=tuple(edits.items()))


# --- [VALUES] ---------------------------------------------------------------------------

NAMESPACE: Final = "datablocks"
STORE: Final = Ownership(kind=bpy.types.Collection, key="revertible_edits", persistence=Persistence.FAKE_USER)
RECORD: Final = RecordProperty(name="ledger", decoder=msgspec.msgpack.Decoder(Ledger))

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
        return ledger().map(lambda held: (self.name, *anchor(holder)) in dict(held.edits))

    def detail(self, holder: Holder, /) -> Outcome[Option[T]]:
        """Returns the record a caller kept with a pending edit."""

        def read(held: Ledger) -> Outcome[Option[T]]:
            kept = dict(held.edits).get((self.name, *anchor(holder)))
            return Ok(NOTHING) if kept is None else converted_value(self.form, self.name, kept).map(Some)

        return ledger().bind(read)

    def apply(
        self, holder: Holder, writes: Iterable[tuple[RnaOwner, Snapshot]], /, *, detail: T | None = None, scope: ExitStack | None = None, report: Callable[[Outcome[None]], object] = unwrap
    ) -> Outcome[WriteReport]:
        """Writes each snapshot to its owner, or nothing when Blender refuses one of their values.

        A second edit of one name and holder adds to the first, and both come off together. A scope takes this edit alone back when it closes, handing `report` the outcome.

        Returns:
            What the edit changed by full data path, paths an owner lacks under `skipped`.
        """
        rows, edit = tuple(writes), (self.name, *anchor(holder))

        def applied(held: Ledger) -> Outcome[WriteReport]:
            chosen = canonical({at: value for owner, snapshot in rows for at, value in replaced(owner, snapshot.values).items()})
            before = dict(chosen)

            def write(owner: RnaOwner, snapshot: Snapshot) -> WriteReport:
                answer, moved = traced(owner, snapshot.values)
                before.update((at, value) for at, value in canonical(moved).items() if at not in before)
                return answer.beneath(repr(owner))

            with ExitStack() as interrupted:
                interrupted.callback(put_back, held, before)
                done = WriteReport.join(starmap(write, rows))
                interrupted.pop_all()
            changes = tuple(Change(edit, *at, value, after, Origin.of(at, value), reset=at not in chosen) for at, value in before.items() for after in held_at(*at).to_list())
            match combined(done.outcome, keep(held.under(before).stacked(edit, changes, detail))).outcome:
                case Error(faults):
                    return Error((faults[0], *faults[1:], *put_back(held, before).swap().default_value(())))
                case _ if scope is not None:
                    scope.callback(lambda: report(put_back(held, before)))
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
        edit = (self.name, *anchor(holder))

        def reverted(held: Ledger) -> Outcome[WriteReport | None]:
            gone = {other for other, _ in held.edits if other == edit or other[1] is None or struct_at(other[1], other[2]).is_none()}
            if not gone:
                return Ok(None)
            taken = {index: change.at for index, change in enumerate(held.changes) if change.edit in gone}
            live = {at: value for at in dict.fromkeys(taken.values()) for value in held_at(*at).to_list()}
            _, found = held.without(taken)
            left, released = held.under(live).without(taken)
            wanted = {change.at: change.undone(live[change.at]) for change in released if change.at in live}
            computed = {at: animated(*at) for at in live}
            if scope is not None:
                scope.callback(lambda: report(put_back(held, live)))
            done = put({at: value for at, value in wanted.items() if value != live[at]})
            for block in dict.fromkeys(block for (block, _), elements in computed.items() if elements):
                block.update_tag(refresh={"TIME"})
                block.update_tag()
            kept = (change.at for change in found if not change.reset and change.at in live and changed_since(change, live[change.at], computed[change.at]))
            lost = (change.at for change in released if change.at not in live or (change.origin is Origin.BLOCK and change.before is None))
            answer = copy.replace(done, kept=tuple(map(full_path, kept)), skipped=(*done.skipped, *map(full_path, lost)))
            return done.outcome.bind(lambda _: keep(Ledger(changes=left, edits=tuple(row for row in held.edits if row[0] not in gone)))).map(lambda _: answer)

        return ledger().bind(reverted)


# --- [LEDGER]


def ledger() -> Outcome[Ledger]:
    """Reads the edits of the file. Removed data-blocks leave it, and a value an override took from its library is what the library holds now."""

    def followed(held: Ledger) -> Ledger:
        changes = tuple(
            copy.replace(change, before=library_value(change.block, change.path).default_value(change.before)) if change.origin is Origin.LIBRARY else change
            for change in held.changes
            if change.block is not None
        )
        return copy.replace(held, changes=changes)

    return STORE.find(NAMESPACE).map(RECORD.read).default_value(Ok(NOTHING)).map(lambda held: held.map(followed).default_with(Ledger))


def keep(held: Ledger, /) -> Outcome[None]:
    """Writes the edits of the file to a hidden collection, which goes with the last one."""
    if not held.edits:
        return STORE.remove(NAMESPACE).map(lambda _: None)
    build = partial(bpy_call, bpy.data.collections, bpy.data.collections.new, f".{STORE.key}")
    return STORE.acquire(NAMESPACE, build, fill=lambda store: RECORD.write(store, held).map(lambda _: store)).map(lambda _: None)


def put_back(held: Ledger, values: Mapping[Address, Held], /) -> Outcome[None]:
    """Returns the file to earlier edits and the values under them."""
    return combined(keep(held), put(values).outcome).map(lambda *_: None)


# --- [MEMBERS]


def canonical(values: Mapping[Address, Held], /) -> dict[Address, Held]:
    """Names each member by the data-block that holds it, so every tool names it alike, and data embedded in another one by that one."""
    embedding = cache(lambda block: embedding_id(block).bind(lambda root: held_path(block, root).map(lambda place: (root, place))))

    def named(root: RnaOwner, path: str) -> Address:
        for holder, member in member_at(root, path).to_list():
            block, place = anchor(holder)
            if isinstance(block, bpy.types.ID):
                outer, base = embedding(block).default_value((block, "")) if block.is_embedded_data else (block, "")
                return outer, joined(joined(base, place), member.name)
        return root, path

    return {named(*at): value for at, value in values.items()}


def library_value(block: RnaOwner, path: str, /) -> Option[Held]:
    """Reads what the library of an override holds at a path."""
    override = block.override_library if isinstance(block, bpy.types.ID) else None
    return NOTHING if override is None or override.reference is None else held_at(override.reference, path)


def animated(block: RnaOwner, path: str, /) -> frozenset[int]:
    """Returns the elements of a member an F-curve, a strip or a driver computes, the first one for a member that is a single value."""

    def curves(owner: bpy.types.ID) -> Iterable[bpy.types.FCurve]:
        data = getattr(owner, "animation_data", None)
        strips = (strip for track in (data.nla_tracks if isinstance(data, bpy.types.AnimData) else ()) for strip in track.strips)
        bags = (held_drivers(owner), held_curves(owner), *(held_curves(owner, strip.action_slot) for strip in strips if strip.action_slot is not None))
        return (curve for bag in bags if bag is not None for curve in bag if not curve.mute)

    for holder, member in member_at(block, path).to_list():
        (owner, place), index = anchor(holder), member.array_index.to_optional() if isinstance(member, Descriptor) else None
        if isinstance(owner, bpy.types.ID):
            name = joined(place, member.prop.identifier if isinstance(member, Descriptor) else member.name)
            held = frozenset(curve.array_index for curve in curves(owner) if curve.data_path == name)
            return held if index is None else frozenset({0}) if index in held else frozenset()
    return frozenset()


def changed_since(change: Change, held: object, computed: frozenset[int], /) -> bool:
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


def frozen(value: object, /) -> object:
    """Returns lists as tuples, at any depth."""
    match value:
        case list(items):
            return tuple(map(frozen, items))
        case dict():
            return {key: frozen(held) for key, held in value.items()}
        case _:
            return value


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RevertibleEdit"]
