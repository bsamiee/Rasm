"""Property writes by data path, what each member held before, and what Blender reset beside them."""

from collections.abc import Callable, Generator, Iterable, Iterator, Mapping
from contextlib import contextmanager, ExitStack, nullcontext
from contextvars import ContextVar
import copy
from functools import partial
from types import MappingProxyType
from typing import Final, Self

import bpy
from expression import Error, Ok, Option
import msgspec

from rasm.datablocks.errors import BlenderReason, bpy_call
from rasm.datablocks.rna.contents import Address, anchor, Held, Items, replaced, surroundings, within
from rasm.datablocks.rna.descriptors import CustomProperty, Descriptor, member_at
from rasm.datablocks.rna.paths import joined, steps
from rasm.datablocks.rna.structs import BpyStruct, is_collection, rna_definition, RnaOwner, target_type
from rasm.datablocks.rna.values import Assignable, Value
from rasm.records.faults import accumulated, converted_value, Fault, Faults, Outcome, Reason
from rasm.records.iterables import grouped
from rasm.records.transactions import unwrap

# --- [VALUES] ---------------------------------------------------------------------------

_NOTED: Final = ContextVar[dict[Address, Held] | None](f"{__name__}_noted", default=None)

# --- [TYPES] ----------------------------------------------------------------------------


class WriteReport(msgspec.Struct, frozen=True, kw_only=True):
    """What a write did, by data path."""

    prior: Mapping[str, Value | BpyStruct] = MappingProxyType({})
    kept: tuple[str, ...] = ()
    skipped: tuple[str, ...] = ()
    outcome: Outcome[None] = Ok(None)

    @property
    def written(self) -> tuple[str, ...]:
        """Paths whose value the write changed, `prior` holding what each was."""
        return tuple(self.prior)

    @classmethod
    def join(cls, reports: Iterable[Self]) -> Self:
        """Concatenates reports in operation order, a path written twice keeping the value it held first."""
        held = tuple(reports)
        rows = tuple(row for report in held for row in report.prior.items())
        return cls(
            prior=MappingProxyType({**dict(rows), **dict(reversed(rows))}),
            kept=tuple(path for report in held for path in report.kept),
            skipped=tuple(path for report in held for path in report.skipped),
            outcome=accumulated(report.outcome for report in held).map(lambda _: None),
        )

    def beneath(self, owner: str) -> "WriteReport":
        """Returns the report with each path reached from where the owner's path starts."""
        place = partial(joined, owner)
        return WriteReport(
            prior=MappingProxyType({place(path): value for path, value in self.prior.items()}), kept=tuple(map(place, self.kept)), skipped=tuple(map(place, self.skipped)), outcome=self.outcome
        )

    def required(self, subject: object) -> Outcome[None]:
        """Returns the outcome with a fault for every path the subject lacks."""
        return accumulated((self.outcome, *(Error(Fault.of(Reason.ABSENT, subject, member=path)) for path in self.skipped))).map(lambda _: None)


class StackEntry[K: str](msgspec.Struct, frozen=True, kw_only=True):
    """A modifier, constraint, shader effect or F-curve modifier of a type, with the members to set on it by data path."""

    kind: K
    values: Mapping[str, Value | BpyStruct] = MappingProxyType({})


class Reading(msgspec.Struct, frozen=True):
    """What a member holds, whether that is the value to write, and when a pass writes it: lengths first, then settings, as both decide what else exists."""

    held: Value | BpyStruct
    same: bool
    rank: int


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [MEMBERS]


def write(owner: RnaOwner, values: Mapping[str, Assignable], /, *, scope: ExitStack | None = None) -> Outcome[Mapping[str, Value | BpyStruct]]:
    """Writes members by data path, a collection by its length, and returns what each one it changed held before.

    The order of the mapping is free, as a member another one resets, or keeps from being written, is written again once that one stands. A missing path is a fault beside those of refused
    values, and every other member is still written. A scope puts back what the write changed, together with what Blender reset beside it.

    Returns:
        What each member the write changed held before, by the path it was given.
    """
    report = scoped(owner, values, scope)
    return report.required(owner).map(lambda _: report.prior)


def differing[V: Assignable](owner: RnaOwner, values: Mapping[str, V]) -> dict[str, V]:
    """Returns the members whose live value is another, a missing path among them."""
    return {path: value for path, value in values.items() if not any(found.same for found in reading(owner, path, value).to_list())}


def scoped(owner: RnaOwner, values: Mapping[str, Assignable], scope: ExitStack | None, /) -> WriteReport:
    """Writes members and has the scope put back all that moved."""
    if scope is None:
        return written(owner, values)
    report, before = traced(owner, values)
    if report.prior:
        scope.callback(lambda: unwrap(put(before).outcome))
    return report


def put(values: Mapping[Address, Held], /) -> WriteReport:
    """Writes values back where they were read, then what that reset beside them, as a rotation turns to other angles when its mode returns.

    Returns:
        What went back by full data path, with what is gone or can no longer hold its value under `skipped`.
    """

    def owners(held: Mapping[Address, Held]) -> Iterable[tuple[RnaOwner, tuple[tuple[str, Held], ...]]]:
        return grouped((owner, (path, value)) for (owner, path), value in held.items()).items()

    done = tuple((owner, *traced(owner, dict(rows))) for owner, rows in owners(values))
    moved = {at: value for *_, before in done for at, value in before.items() if at not in values}
    lost = tuple(fault.subject for owner, rows in owners(moved) for faults in written(owner, dict(rows)).outcome.swap().to_option().to_list() for fault in faults)
    report = WriteReport.join(answer.beneath(repr(owner)) for owner, answer, _ in done)
    return copy.replace(report, skipped=(*report.skipped, *lost))


# --- [PASSES]


def written(owner: RnaOwner, values: Mapping[str, Held], /) -> WriteReport:
    """Writes members in passes until each holds its value or a pass leaves them as an earlier one did."""
    rows = dict(flattened(values))

    def read() -> dict[str, Reading]:
        live = owner if is_collection(owner) else owner.type_recast()
        return {path: found for path, value in rows.items() for found in reading(live, path, value).to_list()}

    def pending(state: Mapping[str, Reading], /) -> dict[str, Value | BpyStruct]:
        return {path: found.held if found is not None else None for path in rows for found in (state.get(path),) if found is None or not found.same}

    def settled(state: dict[str, Reading], passes: tuple[dict[str, Value | BpyStruct], ...], /) -> tuple[dict[str, Reading], dict[str, Faults]]:
        if not passes[-1]:
            return state, {}
        refused = attempted(owner, rows, sorted(passes[-1], key=lambda path: state[path].rank if path in state else 3))
        later = read() if len(rows) > 1 else state
        left = pending(later)
        if left in passes:
            return later | state, {path: faults for path, faults in refused.items() if path in left}
        seen, faults = settled(later, (*passes, left))
        return seen | state, faults

    try:
        first = read()
        seen, faults = settled(first, (pending(first),))
    except ReferenceError as error:
        return lost(owner, error)
    return WriteReport(
        prior=MappingProxyType({path: seen[path].held for path in rows if path in seen and not seen[path].same and path not in faults}),
        skipped=tuple(path for path in rows if path not in seen and not within(path, faults)),
        outcome=accumulated(map(Error, faults.values())).map(lambda _: None),
    )


def lost(owner: RnaOwner, error: ReferenceError, /) -> WriteReport:
    """Reports a struct Blender has freed."""
    return WriteReport(outcome=Error(Fault.of(BlenderReason.REFUSED, owner, error)))


def attempted(owner: RnaOwner, rows: Mapping[str, Assignable], order: Iterable[str], /) -> dict[str, Faults]:
    """Writes members once each in order, leaving alone what lies in a collection Blender would not resize.

    An update function takes the scene of the context, so the scene written stands in for another one there.

    Returns:
        The refusals by path.
    """
    refused: dict[str, Faults] = {}
    curves: dict[bpy.types.CurveMapping | bpy.types.CurveProfile, None] = {}
    block = owner.id_data

    with bpy.context.temp_override(scene=block) if isinstance(block, bpy.types.Scene) and block != bpy.context.scene else nullcontext():
        for path in order:
            live = owner if is_collection(owner) else owner.type_recast()
            for holder, member in member_at(live, path).to_list() if not within(path, refused) else ():
                match member:
                    case Descriptor(prop=bpy.types.CollectionProperty() as prop):
                        answer: Outcome[object] = converted_value(int, prop, rows[path]).bind(partial(resized, holder, prop, item_names(path, rows)))
                    case _:
                        answer = member.write(holder, rows[path])
                for first, *rest in answer.swap().to_option().to_list():
                    place = joined(repr(owner), path)
                    refused[path] = (copy.replace(first, subject=place), *(copy.replace(fault, subject=place) for fault in rest))
                curves |= dict.fromkeys(holding_curves(holder))
        for curve in curves:
            curve.update()
    return refused


def resized(holder: RnaOwner, prop: bpy.types.CollectionProperty, names: tuple[str, ...], wanted: int, /) -> Outcome[None]:
    """Gives a collection its length. Later writes fill the new items, each named as its path is."""
    items = getattr(holder, prop.identifier)
    size = sum(held is not None for held in items)
    make: Callable[[int], object]
    match target_type(prop):
        case bpy.types.CurveMapPoint:
            make = lambda _: items.new(0.0, 0.0)
        case bpy.types.CurveProfilePoint:
            make = lambda _: items.add(0.0, 0.0)
        case bpy.types.ColorRampElement:
            make = lambda _: items.new(0.0)
        case bpy.types.FreestyleLineSet:
            make = lambda index: items.new(names[index] if index < len(names) else rna_definition(bpy.types.FreestyleLineSet).name)
        case kind if kind is not None and prop.is_runtime and issubclass(kind, bpy.types.PropertyGroup):
            make = lambda _: items.add()
        case _:
            return Error(Fault.of(Reason.OUTSIDE, prop, wanted, member=size))

    def resize() -> None:
        for index in range(size, wanted):
            make(index)
        for _ in range(size - wanted):
            items.remove(len(items) - 1 if prop.is_runtime else items[-1])

    return bpy_call(prop, resize)


def item_names(path: str, paths: Iterable[str], /) -> tuple[str, ...]:
    """Returns the names by which paths reach the items of a collection, in the order they first do."""
    firsts = (step for held in paths if held.startswith(f"{path}[") for step in steps(held.removeprefix(path)).default_value(())[:1])
    return tuple(dict.fromkeys(key for step in firsts if isinstance(step, tuple) for key in step))


def holding_curves(struct: RnaOwner, /) -> Iterator[bpy.types.CurveMapping | bpy.types.CurveProfile]:
    """Yields the curve a struct is or belongs to, whose table Blender builds again only when told."""
    if isinstance(struct, bpy.types.CurveMapping | bpy.types.CurveProfile | bpy.types.CurveMap | bpy.types.CurveMapPoint | bpy.types.CurveProfilePoint):
        yield from (held for held in (*struct.rna_ancestors(), struct) if isinstance(held, bpy.types.CurveMapping | bpy.types.CurveProfile))


# --- [TRACES]


@contextmanager
def noting() -> Generator[Mapping[Address, Held]]:
    """Yields what every member held before the writes of the scope that can be taken back, by data-block and path, as they come."""
    noted: dict[Address, Held] = {}
    token = _NOTED.set(noted)
    try:
        yield noted
    finally:
        _NOTED.reset(token)


def traced(owner: RnaOwner, values: Mapping[str, Held], /) -> tuple[WriteReport, Mapping[Address, Held]]:
    """Writes members and returns, beside the report, what they and all that Blender reset beside them held before, by data-block and path."""
    rows = dict(flattened(values))
    try:
        root, prefix = anchor(owner)
        own = replaced(owner, rows)
        changing = tuple(joined(prefix, path) for path in differing(owner, rows))
        beside = surroundings(root, changing)
        report = written(owner, rows)
        after = surroundings(root, changing)
    except ReferenceError as error:
        return lost(owner, error), {}
    paths = tuple(path for _, path in own)
    before = own | {(root, path): held for path, held in beside.items() if path not in paths and not within(path, paths) and (path not in after or after[path] != held)}
    if (noted := _NOTED.get()) is not None:
        noted.update({at: held for at, held in before.items() if at not in noted})
    return report, before


# --- [READING]


def flattened(values: Mapping[str, Held], /) -> Iterator[tuple[str, Assignable]]:
    """Yields each value by its whole path, what a collection holds beneath the path of the collection."""
    for path, value in values.items():
        yield from (((joined(path, rest), held) for rest, held in value.values.items()) if isinstance(value, Items) else ((path, value),))


def reading(owner: RnaOwner, path: str, value: Held, /) -> Option[Reading]:
    """Reads the member at a path beside the value to write."""

    def read(at: tuple[RnaOwner, Descriptor | CustomProperty]) -> Reading:
        holder, member = at
        held = member.live(holder)
        match member:
            case Descriptor(prop=bpy.types.CollectionProperty()):
                rank = 0
            case Descriptor(prop=bpy.types.EnumProperty()):
                rank = 1
            case _:
                rank = 2
        return Reading(held, member.equal(held, value), rank)

    return member_at(owner, path).map(read)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["StackEntry", "WriteReport", "differing", "write"]
