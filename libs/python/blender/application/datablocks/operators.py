"""Native Blender operator lookup and invocation."""

from collections.abc import Callable, Mapping
from contextlib import nullcontext
from typing import Protocol, runtime_checkable, TYPE_CHECKING

import bpy
from expression import Error, Ok
from expression.extra.result import catch

from rasm.datablocks.rna.values import Scalar
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.transactions import unwrap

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
    properties: Mapping[str, OperatorValue | set[str] | None],
    /,
    *,
    context: "rna_enums.OperatorContextItems" = "EXEC_DEFAULT",
    undo: bool = False,
    override: bpy.types.ContextTempOverride | None = None,
    accept: frozenset["rna_enums.OperatorReturnItems"] = frozenset({"FINISHED", "RUNNING_MODAL", "INTERFACE", "PASS_THROUGH"}),
) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
    """Runs an operator and returns its whole result when that has an accepted flag, any result for an empty set. A property at `None` is left to Blender."""
    keywords = {key: value for key, value in properties.items() if value is not None}

    def invoked(target: _Handle) -> Outcome[frozenset["rna_enums.OperatorReturnItems"]]:
        def request() -> str:
            return f"bpy.ops.{target.idname_py()}({', '.join(f'{key}={value!r}' for key, value in keywords.items())})"

        try:
            with nullcontext() if override is None else override:
                answer: frozenset[rna_enums.OperatorReturnItems] = frozenset(target(context, undo, **keywords))
        except AttributeError as error:
            return Error(Fault.of(Reason.ABSENT, "bpy.ops", error, member=target.idname_py()))
        except (RuntimeError, TypeError) as error:
            return Error(Fault.of(Reason.FAILED, request(), error))
        return Ok(answer).filter_with(lambda returned: not accept or not returned.isdisjoint(accept), lambda returned: Fault.of(Reason.FAILED, request(), ", ".join(sorted(returned))))

    return _handle(operator).bind(invoked)


def operator_type(operator: OperatorFunction | str, /) -> Outcome[bpy.types.Struct]:
    """Returns the RNA definition of the operator callable or identifier."""
    return _handle(operator).bind(lambda held: catch(held.get_rna_type, exception=KeyError)().map_error(lambda error: Fault.of(Reason.ABSENT, "bpy.ops", error, member=held.idname_py())))


def operator_idname(operator: OperatorFunction | str, /) -> str:
    """Returns the `category.name` Python identifier of an operator."""
    return unwrap(_handle(operator)).idname_py()


def _handle(operator: OperatorFunction | str, /) -> Outcome[_Handle]:
    """Returns the native callable of a `bpy.ops` function or of its `category.name`."""
    match operator:
        case str():
            category, _, name = operator.partition(".")
            found: object = getattr(getattr(bpy.ops, category, None), name, None) if category and name else None
        case _:
            found = operator
    return Ok(found) if isinstance(found, _Handle) else Error(Fault.of(Reason.INVALID, operator, "expected a function of bpy.ops or its 'category.name'"))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["OperatorFunction", "OperatorValue", "call_operator", "operator_idname", "operator_type"]
