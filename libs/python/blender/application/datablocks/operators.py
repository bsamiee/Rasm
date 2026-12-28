"""Native Blender operator lookup and invocation."""

from collections.abc import Callable, Mapping
from contextlib import nullcontext
from typing import Protocol, runtime_checkable, TYPE_CHECKING

import bpy
from expression import Error, NOTHING, Nothing, Ok, Option, Some

from rasm.datablocks.rna.values import Scalar
from rasm.records.faults import Fault, Outcome, Reason

if TYPE_CHECKING:
    from bpy.stub_internal import rna_enums

# --- [TYPES] ----------------------------------------------------------------------------

type OperatorFunction = Callable[[rna_enums.OperatorContextItems, bool], set[rna_enums.OperatorReturnItems]]
type OperatorValue = Scalar | tuple[Scalar, ...] | Mapping[str, OperatorValue]


@runtime_checkable
class _Handle(Protocol):
    def __call__(self, *execution: *tuple["rna_enums.OperatorContextItems", bool], **properties: object) -> set["rna_enums.OperatorReturnItems"]: ...
    def idname_py(self, /) -> str: ...
    def get_rna_type(self, /) -> bpy.types.Struct: ...


# --- [OPERATIONS] -----------------------------------------------------------------------


def call_operator(
    operator: OperatorFunction | str,
    properties: Mapping[str, OperatorValue | set[str] | Option[OperatorValue]],
    /,
    *,
    context: "rna_enums.OperatorContextItems" = "EXEC_DEFAULT",
    undo: bool = False,
    override: Option[bpy.types.ContextTempOverride] = NOTHING,
    accept: frozenset["rna_enums.OperatorReturnItems"] = frozenset({"FINISHED", "RUNNING_MODAL", "INTERFACE", "PASS_THROUGH"}),
) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
    """Returns the full native result when any accepted flag is present. An empty set accepts every result."""
    keywords = {key: value for key, held in properties.items() for value in (held.to_list() if isinstance(held, Some | Nothing) else (held,))}

    def invoked(target: _Handle) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
        def request() -> str:
            return f"bpy.ops.{target.idname_py()}({', '.join(f'{key}={value!r}' for key, value in keywords.items())})"

        try:
            with override.default_with(nullcontext):
                answer: frozenset[rna_enums.OperatorReturnItems] = frozenset(target(context, undo, **keywords))
        except AttributeError as error:
            return Error(Fault.of(Reason.ABSENT, "bpy.ops", error, member=target.idname_py()))
        except (RuntimeError, TypeError) as error:
            return Error(Fault.of(Reason.FAILED, request(), error))
        return Ok(answer).filter_with(lambda returned: not accept or not returned.isdisjoint(accept), lambda returned: Fault.of(Reason.FAILED, request(), ", ".join(sorted(returned))))

    return _resolved_operator(operator).bind(invoked)


def _resolved_operator(operator: OperatorFunction | str, /) -> Outcome[_Handle]:
    """Resolves either a `category.name` `bl_idname` string or a live `bpy.ops` callable handle."""
    match operator:
        case str(bl_idname):
            category, _, name = bl_idname.partition(".")
            if not (category and name):
                return Error(Fault.of(Reason.INVALID, bl_idname, "expected 'category.name' bl_idname"))
            try:
                return Ok(getattr(getattr(bpy.ops, category), name))
            except AttributeError as error:
                return Error(Fault.of(Reason.ABSENT, "bpy.ops", error, member=bl_idname))
        case _Handle() as handle:
            return Ok(handle)
        case _:
            return Error(Fault.of(Reason.INVALID, operator, member="bpy.ops"))


def operator_type(operator: OperatorFunction | str, /) -> Outcome[bpy.types.Struct]:
    """Returns the RNA definition of the operator callable or identifier."""

    def definition(handle: _Handle) -> Outcome[bpy.types.Struct]:
        try:
            return Ok(handle.get_rna_type())
        except KeyError as error:
            return Error(Fault.of(Reason.ABSENT, "bpy.ops", error, member=handle.idname_py()))

    return _resolved_operator(operator).bind(definition)


def operator_idname(operator: object, /) -> str:
    """Returns the `category.name` Python identifier of a `bpy.ops` operator handle."""
    match operator:
        case _Handle() as native:
            return native.idname_py()
        case _:
            raise TypeError(operator)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["OperatorFunction", "OperatorValue", "call_operator", "operator_idname", "operator_type"]
