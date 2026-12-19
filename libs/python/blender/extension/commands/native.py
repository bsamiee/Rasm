"""Native Blender operator lookup and invocation."""

from collections.abc import Callable, Mapping
from contextlib import nullcontext
from typing import Protocol, runtime_checkable, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Nothing, Ok, Option, Some

from rasm.records.faults import Fault, Outcome, Reason

from ..data.rna.descriptors import Scalar

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type Operation = Callable[[rna_enums.OperatorContextItems, bool], set[rna_enums.OperatorReturnItems]]
type Setting = Scalar | tuple[Scalar, ...] | Mapping[str, Setting]


@runtime_checkable
class Identified(Protocol):
    def __call__(self, *execution: *tuple["rna_enums.OperatorContextItems", bool], **properties: object) -> set["rna_enums.OperatorReturnItems"]: ...
    def idname_py(self, /) -> str: ...
    def get_rna_type(self, /) -> bpy.types.Struct: ...


# --- [OPERATIONS] -----------------------------------------------------------------------


def called(
    operator: Operation | str,
    properties: Mapping[str, Setting | set[str] | Option[Setting]],
    /,
    *,
    context: "rna_enums.OperatorContextItems" = "EXEC_DEFAULT",
    undo: bool = False,
    override: Option[bpy.types.ContextTempOverride] = NOTHING,
    accept: frozenset["rna_enums.OperatorReturnItems"] = frozenset({"FINISHED", "RUNNING_MODAL", "INTERFACE", "PASS_THROUGH"}),
) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
    """Returns the full native result when any accepted flag is present. An empty set accepts every result."""
    keywords = {key: value for key, held in properties.items() for value in (held.to_list() if isinstance(held, Some | Nothing) else (held,))}

    def invoked(resolved: tuple[str, Identified]) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
        identifier, target = resolved

        def request() -> str:
            return f"bpy.ops.{identifier}({', '.join(f'{key}={value!r}' for key, value in keywords.items())})"

        try:
            with override.default_with(nullcontext):
                answer: frozenset[rna_enums.OperatorReturnItems] = frozenset(target(context, undo, **keywords))
        except AttributeError as error:
            return Error(Fault.of(Reason.ABSENT, "bpy.ops", error, member=identifier))
        except (RuntimeError, TypeError) as error:
            return Error(Fault.of(Reason.FAILED, request(), error))
        return Ok(answer).filter_with(lambda returned: not accept or not returned.isdisjoint(accept), lambda returned: Fault.of(Reason.FAILED, request(), ", ".join(sorted(returned))))

    return resolved_operator(operator).bind(invoked)


def resolved_operator(operator: Operation | str, /) -> Outcome[tuple[str, Identified]]:
    """Resolves either a `category.name` `bl_idname` string or a live `bpy.ops` callable handle."""
    match operator:
        case str(bl_idname):
            match bl_idname.split(".", 1):
                case [category, name] if category and name:
                    try:
                        resolved: Identified = getattr(getattr(bpy.ops, category), name)
                    except AttributeError as error:
                        return Error(Fault.of(Reason.ABSENT, "bpy.ops", error, member=bl_idname))
                    return Ok((bl_idname, resolved))
                case _:
                    return Error(Fault.of(Reason.INVALID, bl_idname, "expected 'category.name' bl_idname"))
        case handle:
            return Ok((handle.idname_py(), handle)) if isinstance(handle, Identified) else Error(Fault.of(Reason.INVALID, handle, member="bpy.ops"))


def operator_type(operator: Operation | str, /) -> Outcome[bpy.types.Struct]:
    """Native operator properties used by Blender's hovered button."""

    def definition(resolved: tuple[str, Identified]) -> Outcome[bpy.types.Struct]:
        identifier, handle = resolved
        try:
            return Ok(handle.get_rna_type())
        except KeyError as error:
            return Error(Fault.of(Reason.ABSENT, "bpy.ops", error, member=identifier))

    return resolved_operator(operator).bind(definition)


def dotted(operator: object, /) -> str:
    """Returns the `category.name` Python identifier of a `bpy.ops` operator handle."""
    match operator:
        case Identified() as native:
            return native.idname_py()
        case _:
            raise TypeError(operator)


# --- [EXPORTS] --------------------------------------------------------------------------


__all__ = ["Operation", "Setting", "called", "dotted", "operator_type"]
