"""Edits undone from a receipt in the file, leaving what someone changed since."""

from collections.abc import Callable, Collection, Iterable, Mapping
from contextlib import ExitStack
import copy
from itertools import starmap
from types import GenericAlias, NoneType
from typing import overload

import bpy
from expression import Error, NOTHING, Ok, Option, option, Some
import msgspec

from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import indexed, joined
from rasm.datablocks.rna.structs import is_collection, path_from_id, RnaOwner
from rasm.datablocks.rna.writes import governed, Held, owned_tree, WriteReport, written_tree
from rasm.datablocks.snapshots.capture import held_value
from rasm.datablocks.snapshots.records import Snapshot
from rasm.datablocks.snapshots.storage import PropertyOwner, RecordProperty
from rasm.records.faults import accumulated, combined, Fault, Outcome, Reason
from rasm.records.fields import Identifier
from rasm.records.mappings import grouped
from rasm.records.transactions import unwrap
from rasm.records.trees import Node, Tree

# --- [TYPES] ----------------------------------------------------------------------------

type Address = tuple[bpy.types.ID, str]
type Rows = tuple[tuple[bpy.types.ID | None, str, object], ...]


class Receipt[T](msgspec.Struct, frozen=True, kw_only=True, array_like=True):
    """Values an edit found and left by ID and data path, `after` unset until every write finished."""

    before: Rows
    after: Rows | None = None
    detail: T | None = None


class RevertibleEdit[T = None](msgspec.Struct, frozen=True, kw_only=True):
    """Snapshots applied under a receipt saved in the file, so a later session can take them back."""

    receipts: RecordProperty[Receipt[T]]

    @overload
    @staticmethod
    def of(namespace: str, key: Identifier, /) -> "RevertibleEdit[None]": ...
    @overload
    @staticmethod
    def of[D](namespace: str, key: Identifier, detail: type[D], /) -> "RevertibleEdit[D]": ...
    @staticmethod
    def of(namespace: str, key: Identifier, detail: type[object] = NoneType, /) -> "RevertibleEdit[object]":
        """Names the receipt within a namespace, with a record type of the caller's to keep beside it when one is given."""
        return RevertibleEdit(receipts=RecordProperty.of(namespace, key, msgspec.msgpack.Decoder(GenericAlias(Receipt, (detail,)))))

    def pending(self, holder: PropertyOwner, /) -> Outcome[bool]:
        """Whether the holder keeps a receipt not yet reverted."""
        return self.receipts.read(holder).map(lambda found: found.is_some())

    def detail(self, holder: PropertyOwner, /) -> Outcome[Option[T]]:
        """Returns the caller's record kept with a pending receipt."""
        return self.receipts.read(holder).map(lambda found: found.bind(lambda receipt: option.of_optional(receipt.detail)))

    def apply(
        self, holder: PropertyOwner, writes: Iterable[tuple[RnaOwner, Snapshot]], /, *, detail: T | None = None, scope: ExitStack | None = None, report: Callable[[Outcome[None]], object] = unwrap
    ) -> Outcome[WriteReport]:
        """Applies each snapshot to its owner and records what each value was and became, by full data path.

        The holder keeps the receipt and can be another ID than the owners. Give it data the file owns, like the scene, as Blender rebuilds a library override
        from its original at each load and drops the receipt with it. A second edit under one receipt keeps the values the first one found. A scope takes this edit alone back when it closes, handing `report` the outcome.

        Returns:
            What the edit changed.
        """
        rows = tuple(writes)
        if not rows:
            return Ok(WriteReport())

        def staged(prior: Option[Receipt[T]], chosen: frozenset[Address], addressed: tuple[Address, ...]) -> Outcome[WriteReport]:
            earlier = prior.default_with(lambda: Receipt(before=(), after=()))
            if earlier.after is None:
                return Error(Fault.of(Reason.ABSENT, holder, member=f"finished edit under {self.receipts.name}"))
            found, left = held_rows(earlier.before), held_rows(earlier.after)
            current, noted = captured(addressed), earlier.detail if detail is None else detail

            def applied(_: None) -> Outcome[WriteReport]:
                if scope is not None:
                    scope.callback(self._put_back, holder, prior, current, report)
                done = WriteReport.join(snapshot.apply(owner).beneath(repr(owner)) for owner, snapshot in rows)
                latest = captured(current)
                touched = tuple(at for at in current if at in chosen or at not in latest or latest[at] != current[at])
                before = {at: current[at] for at in touched} | found
                after = left | {at: latest[at] if latest[at] != current[at] else left.get(at, current[at]) for at in touched if at in latest}
                kept = Receipt(before=receipt_rows(before), after=receipt_rows(after), detail=noted)
                return combined(done.outcome, self.receipts.write(holder, kept)).map(lambda *_: done)

            return self.receipts.write(holder, Receipt(before=receipt_rows(current | found), detail=noted)).bind(applied)

        return combined(self.receipts.read(holder), accumulated(starmap(addresses, rows))).bind(
            lambda prior, found: staged(prior, frozenset(at for own, _ in found for at in own), tuple(dict.fromkeys(at for held in zip(*found, strict=True) for part in held for at in part)))
        )

    def revert(self, holder: PropertyOwner, /, *, scope: ExitStack | None = None, report: Callable[[Outcome[None]], object] = unwrap) -> Outcome[WriteReport | None]:
        """Puts back every value still as the edit left it and drops the receipt, None without one.

        A refused value keeps the receipt, so the revert can run again.

        Returns:
            What was restored by full data path, with what someone changed since under `kept` and what no longer exists under `skipped`.
        """

        def reverted(receipt: Receipt[T]) -> Outcome[WriteReport | None]:
            before, after = held_rows(receipt.before), held_rows(receipt.after or ())
            live = captured(before)
            edited = dict.fromkeys(at for at, value in live.items() if receipt.after is not None and value != before[at] and value != after.get(at, before[at]))
            if scope is not None:
                scope.callback(self._put_back, holder, Some(receipt), live, report)
            done = put({at: value for at, value in before.items() if at not in edited})
            kept = copy.replace(done, kept=tuple(joined(repr(block), path) for block, path in edited))
            return done.outcome.bind(lambda _: self.receipts.remove(holder)).map(lambda _: kept)

        return self.receipts.read(holder).bind(lambda found: found.map(reverted).default_value(Ok(None)))

    def _put_back(self, holder: PropertyOwner, prior: Option[Receipt[T]], values: Mapping[Address, Held], report: Callable[[Outcome[None]], object], /) -> None:
        receipt = prior.map(lambda held: self.receipts.write(holder, held)).default_with(lambda: self.receipts.remove(holder).map(lambda _: None))
        report(combined(receipt, put(values).outcome).map(lambda *_: None))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [VALUES]


def addresses(owner: RnaOwner, snapshot: Snapshot, /) -> Outcome[tuple[tuple[Address, ...], tuple[Address, ...]]]:
    """Returns where a snapshot writes on an owner, a curve or collection whole, and what the settings among it reset."""
    own = snapshot.reached(owner)
    beside = ((struct, name) for struct, names in governed(owner, own) for name in names)
    return combined(accumulated(address(owner, path) for path in own), accumulated(starmap(address, beside))).outcome


def address(owner: RnaOwner, path: str, /) -> Outcome[Address]:
    """Returns the ID holding a path and the path from it, through the owner's ID for data embedded in one."""

    def placed(struct: RnaOwner, rest: str) -> Option[Address]:
        block = struct.id_data
        if not isinstance(block, bpy.types.ID) or is_collection(struct):
            return NOTHING
        return path_from_id(struct).map(lambda at: (block, joined(at, rest)))

    def nearest(holder: RnaOwner, descriptor: Descriptor) -> Option[Address]:
        own = placed(holder, indexed(descriptor.prop.identifier, descriptor.coordinates))
        return own.filter(lambda at: not at[0].is_embedded_data).or_else_with(lambda: placed(owner, path))

    return Descriptor.located(owner, path).bind(lambda found: nearest(*found).to_result_with(lambda: Fault.of(Reason.OUTSIDE, owner, type(owner), member=bpy.types.ID)))


def captured(at: Collection[Address], /) -> dict[Address, Held]:
    """Reads the live value at each address that still exists, each ID in the class its type setting gives it now."""
    blocks = {block: block.type_recast() for block, _ in at}
    return {(block, path): value for block, path in at for value in held_value(blocks[block], path).to_list()}


def put(values: Mapping[Address, Held], /) -> WriteReport:
    """Writes values back to their IDs, reporting full data paths."""
    blocks = grouped((block, (path, value)) for (block, path), value in values.items())
    return WriteReport.join(written_tree(block, owned_tree(dict(rows))).beneath(repr(block)) for block, rows in blocks.items())


# --- [RECEIPTS]


def receipt_rows(values: Mapping[Address, Held], /) -> Rows:
    """Returns values as receipt rows."""
    return tuple((block, path, value) for (block, path), value in values.items())


def held_rows(rows: Rows, /) -> dict[Address, Held]:
    """Reads receipt rows back, leaving out those of a removed ID."""
    return {(block, path): held(value) for block, path, value in rows if block is not None}


def held(value: object, /) -> Held:
    """Restores the tuples and trees MessagePack hands back as lists and mappings."""
    match value:
        case bool() | int() | float() | str() | None | bpy.types.ID():
            return value
        case list(items):
            return msgspec.convert(items, tuple[bool | int | float | str, ...])
        case dict():
            tree = msgspec.convert(value, Tree[object, str, str])
            return Tree(roots=tree.roots, rows=tuple((key, Node[Held, str, str](rows=tuple((name, held(row)) for name, row in node.rows), children=node.children)) for key, node in tree.rows))
        case other:
            raise TypeError(other)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["RevertibleEdit"]
