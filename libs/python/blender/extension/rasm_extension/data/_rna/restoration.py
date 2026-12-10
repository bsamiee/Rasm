"""Restoration: native value captures, operation before and after values stored by ID, decoded against current IDs, and restored where live values still match."""

from collections import defaultdict
from collections.abc import Callable, Iterable
from functools import partial
from itertools import groupby

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
from expression.extra.result import catch
import msgspec

from rasm_extension.data._lifecycle.reports import Refusal
from rasm_extension.data._rna.descriptors import converted_value, Descriptor, sequenced, Value, written
from rasm_extension.data._rna.paths import Native, NativeOwner, rna, RnaPath, Struct, struct_at
from rasm_extension.data._rna.snapshots import Applied, applied_tree, Capture, referenced
from rasm_records import accumulated, Fault, Outcome, Owner, paired, Reason, revert, transfer, Tree

# --- [TYPES] ----------------------------------------------------------------------------

type NativeValue = tuple[NativeOwner, Value | Struct | Tree[NativeValue, RnaPath, RnaPath]]
type NativeTree = Tree[NativeValue, RnaPath, RnaPath]
type _StoredTree = Tree[tuple[tuple[object, RnaPath], object], RnaPath, RnaPath]

# --- [MODELS] ---------------------------------------------------------------------------


class BeforeAfter(msgspec.Struct, frozen=True, kw_only=True, array_like=True):
    """Stored before and after values of one operation, after unset until write finishes."""

    before: _StoredTree
    after: _StoredTree | None = None

    def decoded(self, owner: object, key: str) -> Outcome[tuple[NativeTree, NativeTree]]:
        """Decodes before and after trees, accumulating faults of both, absent fault before write finishes."""
        return paired(_decoded(self.before), option.of_optional(self.after).to_result_with(lambda: Fault.of(Reason.ABSENT, owner, member=f"{key}.after")).bind(_decoded))

    def restored(self) -> Outcome[None]:
        """Restores members still at their after values, every before value of an operation that never finished."""

        def live(before: NativeTree) -> Outcome[NativeTree]:
            return accumulated(
                native(root, Some(tuple(descriptor for name, _ in held.rows for descriptor in Descriptor.resolve(root, (*path, *name), bpy.types.Property).to_option().to_list())))
                for _, held in before.rows
                for _, ((root, path), _) in held.rows[:1]
            ).map(Tree[NativeValue, RnaPath, RnaPath].joined)

        def reverted(before: NativeTree, after: NativeTree) -> Outcome[None]:
            kept = frozenset((key, name) for key, held in after.rows for name, _ in held.rows)
            missing = tuple(
                Error(Fault.of(Reason.ABSENT, struct, member=rna(name)))
                for key, held in before.rows
                for name, ((root, path), _) in held.rows
                if (key, name) not in kept
                for struct, _ in Descriptor.located(root, (*path, *name)).to_option().to_list()
            )
            captures = tuple(
                (key, name, native(root, Some((descriptor,))))
                for key, held in after.rows
                for name, ((root, path), _) in held.rows
                for descriptor in Descriptor.resolve(root, (*path, *name), bpy.types.Property).to_option().to_list()
            )
            current = Tree(
                roots=after.roots,
                rows=tuple(
                    (
                        key,
                        Owner[NativeValue, RnaPath, RnaPath](
                            rows=tuple((name, value) for _, name, capture in captured for tree in capture.to_option().to_list() for _, held in tree.rows for _, value in held.rows)
                        ),
                    )
                    for key, captured in groupby(captures, key=lambda row: row[0])
                ),
            )
            writes = tuple(
                (struct, (applied_tree(struct, value, lambda _, row: row[1]) if isinstance(value, Tree) else Applied.reported((*key, *name), written(struct, name, value))).outcome)
                for key, struct, _, (name, value) in sequenced(
                    (edit.key, struct, descriptor, (name, value))
                    for edit in revert(current, transfer(before, after))
                    for name, ((root, path), value) in edit.after.items()
                    for struct, descriptor in Descriptor.located(root, (*path, *name)).to_option().to_list()
                )
            )
            for curve in dict.fromkeys(struct for struct, _ in writes if isinstance(struct, bpy.types.CurveMapping | bpy.types.CurveProfile)):
                curve.update()
            return accumulated((*missing, *(capture.map(lambda _: None) for _, _, capture in captures), *(outcome for _, outcome in writes))).map(lambda _: None)

        return _decoded(self.before).bind(lambda before: option.of_optional(self.after).map(_decoded).default_with(lambda: live(before)).bind(partial(reverted, before)))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [CAPTURE]


def native(owner: Native, selection: Option[tuple[Descriptor, ...]] = NOTHING, prior: Option[NativeTree] = NOTHING) -> Outcome[NativeTree]:
    """Captures live values for restoration, owners keyed by ID session and path, collections and curves held whole.

    Args:
        owner: Struct whose members the tree holds.
        selection: Members to capture, every saved member when Nothing.
        prior: Tree whose values the capture keeps, adding paths it lacks.

    Returns:
        Native tree, refused fault for a removed struct.
    """
    return catch(Capture[NativeValue](owner, partial(_native_read, owner), selection, prior=prior, native=True, inactive=True).tree, exception=ReferenceError)().map_error(
        partial(Fault.of, Refusal.REFUSED, owner)
    )


def _native_read(owner: Native, descriptor: Descriptor, struct: Native, _enclosing: frozenset[tuple[int, str]], compound: Option[NativeTree]) -> Option[NativeValue]:
    """Reads one member for restoration under owner: compounds walked whole, pointers held, values as read, an enum matching no item left out."""
    match descriptor.prop, compound.default_with(lambda: descriptor.live(struct)):
        case bpy.types.EnumProperty(is_enum_flag=False), "":
            return NOTHING
        case _, value:
            return Some((referenced(owner, struct, descriptor.owner), value))


# --- [STORAGE]


def persisted(tree: NativeTree) -> Outcome[_StoredTree]:
    """Converts native restoration tree to ID-keyed stored form."""

    def member(row: NativeValue) -> Outcome[tuple[tuple[object, RnaPath], object]]:
        target, value = row
        match target[0], value:
            case bpy.types.ID(), Tree() as compound:
                return persisted(compound).map(lambda held: (target, held))
            case bpy.types.ID(), bpy.types.bpy_struct() as struct if not isinstance(struct, bpy.types.ID):
                return Error(Fault.of(Reason.OUTSIDE, target, type(struct).__name__, member=bpy.types.ID))
            case bpy.types.ID(), _:
                return Ok(row)
            case holder, _:
                return Error(Fault.of(Reason.OUTSIDE, holder, type(holder).__name__, member=bpy.types.ID))

    return accumulated(
        accumulated(member(value).map(lambda row: (name, row)) for name, value in held.rows).map(lambda rows: (key, Owner(rows=rows, children=held.children))) for key, held in tree.rows
    ).map(lambda rows: Tree(roots=tree.roots, rows=rows))


def _decoded(tree: _StoredTree) -> Outcome[NativeTree]:
    """Validates stored ID references and rebuilds keys from current IDs, members of removed IDs left out.

    Args:
        tree: Stored tree.

    Returns:
        Native tree, outside fault for a stored value no member accepts.
    """

    def value_of(descriptor: Descriptor, value: object) -> Outcome[Value | Struct | NativeTree]:
        subject = rna(descriptor.path)
        match descriptor.prop, value:
            case _ if descriptor.compound:
                return converted_value(value, _StoredTree, subject).bind(compound)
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

    def compound(source: _StoredTree) -> Outcome[NativeTree]:
        return accumulated(
            accumulated(answer for name, row in held.rows for answer in member(lambda block, path, at: Descriptor.resolve(type(block), (*path, *at), bpy.types.Property).to_option(), name, row)).map(
                lambda rows: (key, Owner[NativeValue, RnaPath, RnaPath](rows=rows, children=held.children))
            )
            for key, held in source.rows
        ).map(lambda rows: Tree(roots=source.roots, rows=rows))

    def rekeyed(rows: tuple[tuple[RnaPath, tuple[tuple[bpy.types.ID, RnaPath], Value | Struct | NativeTree]], ...]) -> NativeTree:
        owners: defaultdict[RnaPath, dict[RnaPath, NativeValue]] = defaultdict(dict)
        for name, ((block, path), value) in rows:
            owners[block.session_uid, *path][name] = ((block, path), value)
        return Tree(roots=tuple(owners), rows=tuple((key, Owner[NativeValue, RnaPath, RnaPath](rows=tuple(values.items()))) for key, values in owners.items()))

    return accumulated(
        answer
        for _, held in tree.rows
        for name, row in held.rows
        for answer in member(lambda block, path, at: struct_at(block, path).bind(lambda struct: Descriptor.resolve(struct, at, bpy.types.Property).to_option()), name, row)
    ).map(rekeyed)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["BeforeAfter", "NativeTree", "NativeValue", "native", "persisted"]
