"""Restoration: native value captures, operation before and after values stored by ID, decoded against current IDs, and restored where live values still match."""

from collections import defaultdict
from collections.abc import Callable, Iterable, Iterator
from contextlib import ExitStack
from functools import partial

import bpy
from expression import Error, NOTHING, Ok, Option, option, snd, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.datablocks.errors import BlenderReason
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import rna, RnaPath
from rasm.datablocks.rna.structs import BpyStruct, NativeOwner, referenced, RnaOwner, struct_at
from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import applied_tree, is_compound, sequenced, updated_curve, WriteReport
from rasm.datablocks.snapshots.capture import Capture
from rasm.records.faults import accumulated, combined, converted_value, Fault, Outcome, Reason
from rasm.records.trees import Node, Tree

# --- [TYPES] ----------------------------------------------------------------------------

type NativeValue = tuple[NativeOwner, Value | BpyStruct | Tree[NativeValue, RnaPath, RnaPath]]
type NativeTree = Tree[NativeValue, RnaPath, RnaPath]
type StoredTree = Tree[tuple[tuple[object, RnaPath], object], RnaPath, RnaPath]


class BeforeAfter(msgspec.Struct, frozen=True, kw_only=True, array_like=True):
    """Stored before and after values of one operation, after unset until write finishes."""

    before: StoredTree
    after: StoredTree | None = None

    def decoded(self, owner: object, key: str) -> Outcome[tuple[NativeTree, NativeTree]]:
        """Decodes before and after trees, accumulating faults of both, absent fault before write finishes."""
        return combined(decoded_tree(self.before), option.of_optional(self.after).to_result_with(lambda: Fault.of(Reason.ABSENT, owner, member=f"{key}.after")).bind(decoded_tree)).outcome

    def restored(self, *, before_write: Callable[[NativeTree], None] | None = None) -> Outcome[None]:
        """Restores unmodified values or all before values when the operation never finished."""
        after = option.of_optional(self.after).map(decoded_tree).default_value(Ok(None))
        return combined(decoded_tree(self.before), after).bind(partial(restore_values, before_write=before_write))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CAPTURE]


def native(owner: RnaOwner, selection: Option[tuple[Descriptor, ...]] = NOTHING, prior: Option[NativeTree] = NOTHING) -> Outcome[NativeTree]:
    """Captures live values for restoration, owners keyed by ID session and path, collections and curves held whole."""
    return catch(Capture[NativeValue](owner, partial(native_read, owner), selection, prior=prior, native=True, inactive=True).tree, exception=ReferenceError)().map_error(
        partial(Fault.of, BlenderReason.REFUSED, owner)
    )


def native_read(owner: RnaOwner, descriptor: Descriptor, struct: RnaOwner, compound: Option[NativeTree]) -> Option[NativeValue]:
    """Reads one member for restoration under owner: compounds walked whole, pointers held, values as read."""
    match descriptor.prop, compound.default_with(lambda: descriptor.live(struct)):
        case bpy.types.EnumProperty(is_enum_flag=False), "":
            return NOTHING
        case _, value:
            return Some((referenced(owner, struct, descriptor.owner), value))


def _captured(template: NativeTree, /) -> Iterator[Outcome[NativeTree]]:
    return (
        native(root, Some(tuple(descriptor for name, _ in held.rows for descriptor in Descriptor.resolve(root, (*path, *name), bpy.types.Property).to_option().to_list())))
        for _, held in template.rows
        for _, ((root, path), _) in held.rows[:1]
    )


# --- [RESTORATION]


def restore_values(before: NativeTree, after: NativeTree | None = None, /, *, before_write: Callable[[NativeTree], None] | None = None) -> Outcome[None]:
    """Restores native RNA captures, preserving edits since the supplied after values."""

    def reset(current: NativeTree) -> Outcome[None]:
        if before_write is not None:
            before_write(current)
        return _reverted(before, current if after is None else after, current)

    captures = tuple(_captured(before if after is None else after))
    joined = Tree[NativeValue, RnaPath, RnaPath].joined
    complete = accumulated(captures)
    if after is None:
        return complete.map(joined).bind(reset)
    current = joined(tuple(value for capture in captures for value in capture.to_option().to_list()))
    return combined(reset(current), complete).map(lambda *_: None)


def _reverted(before: NativeTree, after: NativeTree, current: NativeTree, /) -> Outcome[None]:
    kept = after.nodes
    missing = tuple(
        Error(Fault.of(Reason.ABSENT, struct, member=rna(name)))
        for key, held in before.rows
        for name, ((root, path), _) in held.rows
        if key not in kept or name not in kept[key].values
        for struct, _ in Descriptor.located(root, (*path, *name)).to_option().to_list()
    )
    writes = sequenced(
        (edit.key, struct, descriptor, (name, value))
        for edit in current.reversals(before.updates_from(after))
        for name, ((root, path), value) in edit.after.items()
        for struct, descriptor in Descriptor.located(root, (*path, *name)).to_option().to_list()
    )
    outcomes = tuple(
        applied_tree(struct, value, snd).outcome if is_compound(value) else WriteReport.reported((*key, *name), descriptor.write(struct, value)).outcome
        for key, struct, descriptor, (name, value) in writes
    )
    seq.iter(updated_curve)(dict.fromkeys(struct for _, struct, _, _ in writes if isinstance(struct, bpy.types.CurveMapping | bpy.types.CurveProfile)))
    return accumulated((*missing, *outcomes)).map(lambda _: None)


def temporary(scope: ExitStack, owner: object, /, **members: object) -> None:
    """Applies native properties and restores their prior values in reverse order."""

    def write(member: tuple[str, object]) -> None:
        name, value = member
        if (prior := getattr(owner, name)) != value:
            scope.callback(setattr, owner, name, prior)
            setattr(owner, name, value)

    seq.iter(write)(members.items())


# --- [STORAGE]


def persisted(tree: NativeTree) -> Outcome[StoredTree]:
    """Converts native restoration tree to ID-keyed stored form."""

    def member(row: NativeValue) -> Outcome[tuple[tuple[object, RnaPath], object]]:
        target, value = row
        match target[0], value:
            case bpy.types.ID(), _ if is_compound(value):
                return persisted(value).map(lambda held: (target, held))
            case bpy.types.ID(), bpy.types.bpy_struct() as struct if not isinstance(struct, bpy.types.ID):
                return Error(Fault.of(Reason.OUTSIDE, target, type(struct).__name__, member=bpy.types.ID))
            case bpy.types.ID(), _:
                return Ok(row)
            case holder, _:
                return Error(Fault.of(Reason.OUTSIDE, holder, type(holder).__name__, member=bpy.types.ID))

    return accumulated(
        accumulated(member(value).map(lambda row: (name, row)) for name, value in held.rows).map(lambda rows: (key, Node(rows=rows, children=held.children))) for key, held in tree.rows
    ).map(lambda rows: Tree(roots=tree.roots, rows=rows))


def decoded_tree(tree: StoredTree) -> Outcome[NativeTree]:
    """Validates stored ID references and rebuilds keys from current IDs, members of removed IDs left out."""

    def value_of(descriptor: Descriptor, value: object) -> Outcome[Value | BpyStruct | NativeTree]:
        subject = rna(descriptor.path)
        match descriptor.prop, value:
            case _ if descriptor.compound:
                return converted_value(value, StoredTree, subject).bind(compound)
            case bpy.types.PointerProperty(), bpy.types.ID() | None:
                return Ok(value)
            case bpy.types.PointerProperty(), _:
                return Error(Fault.of(Reason.OUTSIDE, subject, type(value).__name__, member=bpy.types.ID))
            case _:
                return converted_value(value, Value, subject)

    def member(
        resolved: Callable[[bpy.types.ID, RnaPath, RnaPath], Option[Descriptor]], name: RnaPath, row: tuple[tuple[object, RnaPath], object]
    ) -> Iterable[Outcome[tuple[RnaPath, tuple[tuple[bpy.types.ID, RnaPath], Value | BpyStruct | NativeTree]]]]:
        (block, path), value = row
        match block:
            case None:
                return ()
            case bpy.types.ID() as owner:
                return (value_of(descriptor, value).map(lambda held: (name, ((owner, path), held))) for descriptor in resolved(owner, path, name).to_list())
            case _:
                return (Error(Fault.of(Reason.OUTSIDE, rna(path), type(block).__name__, member=bpy.types.ID)),)

    def compound(source: StoredTree) -> Outcome[NativeTree]:
        return accumulated(
            accumulated(answer for name, row in held.rows for answer in member(lambda block, path, at: Descriptor.resolve(type(block), (*path, *at), bpy.types.Property).to_option(), name, row)).map(
                lambda rows: (key, Node[NativeValue, RnaPath, RnaPath](rows=rows, children=held.children))
            )
            for key, held in source.rows
        ).map(lambda rows: Tree(roots=source.roots, rows=rows))

    def rekeyed(rows: tuple[tuple[RnaPath, tuple[tuple[bpy.types.ID, RnaPath], Value | BpyStruct | NativeTree]], ...]) -> NativeTree:
        owners: defaultdict[RnaPath, dict[RnaPath, NativeValue]] = defaultdict(dict)
        seq.iter(lambda row: owners[row[0]].__setitem__(row[1], row[2]))(((block.session_uid, *path), name, value) for name, value in rows for block, path in (value[0],))
        return Tree(roots=tuple(owners), rows=tuple((key, Node[NativeValue, RnaPath, RnaPath](rows=tuple(values.items()))) for key, values in owners.items()))

    return accumulated(
        answer
        for _, held in tree.rows
        for name, row in held.rows
        for answer in member(lambda block, path, at: struct_at(block, path).bind(lambda struct: Descriptor.resolve(struct, at, bpy.types.Property).to_option()), name, row)
    ).map(rekeyed)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BeforeAfter", "NativeTree", "NativeValue", "StoredTree", "native", "persisted", "temporary"]
