"""Members a rollback can write back, and the records a tree or node stores."""

from collections.abc import Iterable
from contextlib import ExitStack

import bpy
from expression import Ok
import msgspec

from rasm.datablocks.errors import bpy_call
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.rna.values import Value
from rasm.records.faults import completed, Outcome

# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [MEMBERS]


def applied_changes(changes: Iterable[Outcome[bool]], /) -> Outcome[bool]:
    """Report whether any member changed after all edits succeed."""
    return completed(changes).map(any)


def writable_members(struct: BpyStruct, /) -> dict[str, Value]:
    """Copies every member a rollback can write back, the name left out."""
    return {descriptor.path: descriptor.read(struct) for descriptor in Descriptor.saved(struct) if not descriptor.prop.is_readonly}


# --- [RECORDS]


def recalled[T](holder: bpy.types.ID | bpy.types.Node, slot: str, form: type[T], /) -> T | None:
    """Reads the record a custom property stores, `None` where nothing was stored."""
    held = holder.get(slot)
    record: T | None = None if held is None else msgspec.json.decode(held, type=form)
    return record


def remembered(holder: bpy.types.ID | bpy.types.Node, slot: str, record: object, rollback: ExitStack, /) -> Outcome[bool]:
    """Stores a changed record under a custom property, which a rollback puts back or removes."""
    prior, encoded = holder.get(slot), msgspec.json.encode(record)

    def restore() -> None:
        match prior:
            case None:
                holder.pop(slot, None)
            case _:
                holder[slot] = prior

    def retained(_: None) -> bool:
        rollback.callback(restore)
        return True

    return Ok(False) if encoded == prior else bpy_call(slot, holder.__setitem__, slot, encoded).map(retained)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
