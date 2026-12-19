"""Native Blender operator lookup and invocation."""

from collections.abc import Callable, Mapping
from contextlib import nullcontext
from typing import TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Nothing, Ok, Option, Some

from rasm.records.faults import Fault, Outcome, Reason

from ..data.rna.descriptors import Scalar

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Operation = Callable[[rna_enums.OperatorContextItems, bool], set[rna_enums.OperatorReturnItems]]
type Setting = Scalar | tuple[Scalar, ...]

# --- [OPERATIONS] -----------------------------------------------------------------------


def called(
    operator: Operation | str,
    properties: Mapping[str, Setting | set[str] | Option[Setting]],
    /,
    *,
    context: "rna_enums.OperatorContextItems" = "EXEC_DEFAULT",
    undo: bool = False,
    override: Option[bpy.types.ContextTempOverride] = NOTHING,
) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
    """Calls a `bpy.ops` operator handle or `category.name` `bl_idname`, leaving Nothing-valued properties unset."""
    keywords = {key: value for key, held in properties.items() for value in (held.to_list() if isinstance(held, Some | Nothing) else (held,))}

    def invoked(resolved: tuple[str, Operation]) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
        identifier, target = resolved
        request = f"bpy.ops.{identifier}({', '.join(f'{key}={value!r}' for key, value in keywords.items())})"
        try:
            with override.default_with(nullcontext):
                answer: frozenset[rna_enums.OperatorReturnItems] = frozenset(target(context, undo, **keywords))
        except AttributeError as error:
            return Error(Fault.of(Reason.ABSENT, "bpy.ops", error, member=identifier))
        except (RuntimeError, TypeError) as error:
            return Error(Fault.of(Reason.FAILED, request, error))
        return Ok(answer).filter_with(
            lambda returned: not returned.isdisjoint(("FINISHED", "RUNNING_MODAL", "INTERFACE")), lambda returned: Fault.of(Reason.FAILED, request, ", ".join(sorted(returned)))
        )

    return resolved_operator(operator).bind(invoked)


def resolved_operator(operator: Operation | str, /) -> Outcome[tuple[str, Operation]]:
    """Resolves either a `category.name` `bl_idname` string or a live `bpy.ops` callable handle."""
    match operator:
        case str(bl_idname):
            match bl_idname.split(".", 1):
                case [category, name] if category and name:
                    try:
                        resolved: Operation = getattr(getattr(bpy.ops, category), name)
                    except AttributeError as error:
                        return Error(Fault.of(Reason.ABSENT, "bpy.ops", error, member=bl_idname))
                    return Ok((bl_idname, resolved))
                case _:
                    return Error(Fault.of(Reason.INVALID, bl_idname, "expected 'category.name' bl_idname"))
        case handle:
            return Ok((dotted(handle), handle))


def dotted(operator: Operation, /) -> str:
    """Returns the `category.name` Python identifier of a `bpy.ops` operator handle."""
    match getattr(operator, "idname_py", None):
        case native if callable(native):
            return str(native())
        case _:
            module = getattr(operator, "__module__", "").removeprefix("bpy.ops.")
            name = getattr(operator, "__name__", "")
            return f"{module}.{name}" if module and name else name


# --- [EXPORTS] --------------------------------------------------------------------------


__all__ = ["Operation", "Setting", "called", "dotted"]
