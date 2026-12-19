"""Restoration: native value captures, operation before and after values stored by ID, decoded against current IDs, and restored where live values still match."""

from collections import defaultdict
from collections.abc import Callable, Iterable, Iterator
from functools import partial

import bpy
from expression import Error, NOTHING, Ok, Option, option, snd, Some
from expression.collections import seq
from expression.extra.result import catch
import msgspec

from rasm.records.faults import accumulated, Fault, Outcome, paired, Reason
from rasm.records.trees import Owner, revert, transfer, Tree

from ...errors import HostReason
from .descriptors import converted_value, Descriptor, sequenced, Value
from .paths import Native, NativeOwner, rna, RnaPath, Struct, struct_at
from .snapshots import Applied, applied_tree, Capture, is_compound, referenced

# --- [TYPES] ----------------------------------------------------------------------------

type NativeValue = tuple[NativeOwner, Value | Struct | Tree[NativeValue, RnaPath, RnaPath]]
type NativeTree = Tree[NativeValue, RnaPath, RnaPath]
type StoredTree = Tree[tuple[tuple[object, RnaPath], object], RnaPath, RnaPath]

# --- [MODELS] ---------------------------------------------------------------------------


class BeforeAfter(msgspec.Struct, frozen=True, kw_only=True, array_like=True):
    """Stored before and after values of one operation, after unset until write finishes."""

    before: StoredTree
    after: StoredTree | None = None

    def decoded(self, owner: object, key: str) -> Outcome[tuple[NativeTree, NativeTree]]:
        """Decodes before and after trees, accumulating faults of both, absent fault before write finishes."""
        return paired(decoded_tree(self.before), option.of_optional(self.after).to_result_with(lambda: Fault.of(Reason.ABSENT, owner, member=f"{key}.after")).bind(decoded_tree))

    def restored(self) -> Outcome[None]:
        """Restores members still at their after values, every before value of an operation that never finished."""

        def reverted(before: NativeTree, after: NativeTree, current: NativeTree) -> Outcome[None]:
            kept = frozenset((key, name) for key, held in after.rows for name, _ in held.rows)
            missing = tuple(
                Error(Fault.of(Reason.ABSENT, struct, member=rna(name)))
                for key, held in before.rows
                for name, ((root, path), _) in held.rows
                if (key, name) not in kept
                for struct, _ in Descriptor.located(root, (*path, *name)).to_option().to_list()
            )
            writes = tuple(
                (struct, (applied_tree(struct, value, snd) if is_compound(value) else Applied.reported((*key, *name), descriptor.write(struct, value))).outcome)
                for key, struct, descriptor, (name, value) in sequenced(
                    (edit.key, struct, descriptor, (name, value))
                    for edit in revert(current, transfer(before, after))
                    for name, ((root, path), value) in edit.after.items()
                    for struct, descriptor in Descriptor.located(root, (*path, *name)).to_option().to_list()
                )
            )
            seq.iter(lambda curve: curve.update())(dict.fromkeys(struct for struct, _ in writes if isinstance(struct, bpy.types.CurveMapping | bpy.types.CurveProfile)))
            return accumulated((*missing, *(outcome for _, outcome in writes))).map(lambda _: None)

        def restored(before: NativeTree) -> Outcome[None]:
            def completed(applied: NativeTree) -> Outcome[None]:
                answers = tuple(_captured(applied))
                current = Tree[NativeValue, RnaPath, RnaPath].joined(tuple(tree for answer in answers for tree in answer.to_option().to_list()))
                return paired(reverted(before, applied, current), accumulated(answers)).map(lambda _: None)

            match self.after:
                case None:
                    return accumulated(_captured(before)).map(Tree[NativeValue, RnaPath, RnaPath].joined).bind(lambda current: reverted(before, current, current))
                case after:
                    return decoded_tree(after).bind(completed)

        return decoded_tree(self.before).bind(restored)


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CAPTURE]


def native(owner: Native, selection: Option[tuple[Descriptor, ...]] = NOTHING, prior: Option[NativeTree] = NOTHING) -> Outcome[NativeTree]:
    """Captures live values for restoration, owners keyed by ID session and path, collections and curves held whole."""
    return catch(Capture[NativeValue](owner, partial(native_read, owner), selection, prior=prior, native=True, inactive=True).tree, exception=ReferenceError)().map_error(
        partial(Fault.of, HostReason.REFUSED, owner)
    )


def native_read(owner: Native, descriptor: Descriptor, struct: Native, compound: Option[NativeTree]) -> Option[NativeValue]:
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
        accumulated(member(value).map(lambda row: (name, row)) for name, value in held.rows).map(lambda rows: (key, Owner(rows=rows, children=held.children))) for key, held in tree.rows
    ).map(lambda rows: Tree(roots=tree.roots, rows=rows))


def decoded_tree(tree: StoredTree) -> Outcome[NativeTree]:
    """Validates stored ID references and rebuilds keys from current IDs, members of removed IDs left out."""

    def value_of(descriptor: Descriptor, value: object) -> Outcome[Value | Struct | NativeTree]:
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
    ) -> Iterable[Outcome[tuple[RnaPath, tuple[tuple[bpy.types.ID, RnaPath], Value | Struct | NativeTree]]]]:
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
                lambda rows: (key, Owner[NativeValue, RnaPath, RnaPath](rows=rows, children=held.children))
            )
            for key, held in source.rows
        ).map(lambda rows: Tree(roots=source.roots, rows=rows))

    def rekeyed(rows: tuple[tuple[RnaPath, tuple[tuple[bpy.types.ID, RnaPath], Value | Struct | NativeTree]], ...]) -> NativeTree:
        owners: defaultdict[RnaPath, dict[RnaPath, NativeValue]] = defaultdict(dict)
        seq.iter(lambda row: owners[row[0]].__setitem__(row[1], row[2]))(((block.session_uid, *path), name, value) for name, value in rows for block, path in (value[0],))
        return Tree(roots=tuple(owners), rows=tuple((key, Owner[NativeValue, RnaPath, RnaPath](rows=tuple(values.items()))) for key, values in owners.items()))

    return accumulated(
        answer
        for _, held in tree.rows
        for name, row in held.rows
        for answer in member(lambda block, path, at: struct_at(block, path).bind(lambda struct: Descriptor.resolve(struct, at, bpy.types.Property).to_option()), name, row)
    ).map(rekeyed)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BeforeAfter", "NativeTree", "NativeValue", "native", "persisted"]
