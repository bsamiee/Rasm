"""Project variable values and transactional updates."""

from contextlib import ExitStack
from pathlib import Path
from typing import TYPE_CHECKING

import bpy
from expression import Error, Ok, option

from rasm.datablocks.rna.values import Value
from rasm.datablocks.rna.writes import assigned, edited, values_of
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.transactions import unwrap

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type VariableValue = Path | str | int | float

# --- [OPERATIONS] -----------------------------------------------------------------------


def variable_value(variable: bpy.types.ProjectVariable, /) -> VariableValue | None:
    """Reads a project variable with file paths distinct from ordinary text."""
    match variable:
        case bpy.types.ProjectVariableFilepath(value=value) | bpy.types.ProjectVariableString(value=value, subtype="FILEPATH"):
            return Path(value)
        case bpy.types.ProjectVariableString(value=value) | bpy.types.ProjectVariableInteger(value=value) | bpy.types.ProjectVariableFloat(value=value):
            return value
        case _:
            return None


def variable_placed(rows: bpy.types.ProjectVariables, rollback: ExitStack, name: str, desired: VariableValue | tuple[VariableValue, str], /) -> Outcome[None]:
    """Inserts or updates a variable with its previous position and type recoverable on rollback."""
    index = rows.find(name)
    prior = rows[index] if index >= 0 else None
    value, description = desired if isinstance(desired, tuple) else (desired, prior.description if prior is not None else "")
    kind, fields = variable_fields(value, description)
    if prior is not None and prior.type == kind:
        return edited(rollback, prior, fields)

    item = rows.new(name, type=kind)
    if item is None:
        return Error(Fault.of(Reason.ABSENT, rows, member=name))

    with ExitStack() as candidate:
        candidate.callback(rows.remove, item)

        def inserted(_: None) -> Outcome[None]:
            if prior is None:
                rollback.enter_context(candidate.pop_all())
                return Ok(None)
            old_kind, old_fields = prior.type, values_of(prior, ("value", "description", "subtype"))

            def restore() -> None:
                unwrap(option.of_optional(rows.new(name, type=old_kind)).to_result_with(lambda: Fault.of(Reason.ABSENT, rows, member=name)).bind(lambda row: assigned(row, old_fields)))
                rows.move(len(rows) - 1, index)

            rows.remove(prior)
            rollback.callback(restore)
            rollback.enter_context(candidate.pop_all())
            return assigned(item, {("name",): name}).map(lambda _: rows.move(len(rows) - 1, index))

        return assigned(item, {(key,): value for key, value in fields.items()}).bind(inserted)


def variable_fields(value: VariableValue, description: str, /) -> tuple["rna_enums.ProjectVariableTypeItems", dict[str, Value]]:
    match value:
        case Path() | str():
            return "STRING", {"description": description, "subtype": "FILEPATH" if isinstance(value, Path) else "NONE", "value": str(value)}
        case int():
            return "INTEGER", {"description": description, "value": value}
        case float():
            return "FLOAT", {"description": description, "value": value}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["VariableValue", "variable_value"]
