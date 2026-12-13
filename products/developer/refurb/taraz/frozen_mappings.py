"""Read-only mapping snapshots that Python 3.15 can store as frozendict."""

from mypy.nodes import ArgKind, AssignmentStmt, CallExpr, DictExpr, DictionaryComprehension, Expression, FuncDef, NameExpr, RefExpr, ReturnStmt, Var
from mypy.types import CallableType, get_proper_type, Instance, Type, TypeInfo
from refurb.error import Error
from refurb.settings import Settings

from .findings import Finding

# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorLiteralMappingProxy(Finding):
    """A fresh mapping wrapped in `types.MappingProxyType` and exposed as `Mapping` can use a Python 3.15 `frozendict`.

    Bad:

    ```
    TABLE: Mapping[str, int] = MappingProxyType({"a": 1})
    ```

    Good:

    ```
    TABLE: Mapping[str, int] = frozendict(a=1)
    ```
    """

    code = 108
    categories = ("builtin",)


# --- [COMPOSITION] ----------------------------------------------------------------------


def check(node: AssignmentStmt | FuncDef, errors: list[Error], settings: Settings) -> None:
    """Reports fresh dictionaries wrapped as proxies where the declared boundary needs only Mapping."""
    def values() -> tuple[tuple[Type | None, Expression], ...]:
        match node:
            case AssignmentStmt(lvalues=[NameExpr(node=Var(type=kind))], rvalue=value):
                return ((kind, value),)
            case FuncDef(type=CallableType(ret_type=kind), body=body):
                return tuple((kind, step.expr) for step in body.body if isinstance(step, ReturnStmt) and step.expr is not None)
            case _:
                return ()

    errors.extend(
        ErrorLiteralMappingProxy.from_node(value, "Write `frozendict(<mapping>)` for the read-only Mapping")
        for kind, value in (values() if settings.get_python_version() >= (3, 15) else ())
        if isinstance(value, CallExpr)
        and isinstance(value.callee, RefExpr)
        and value.callee.fullname == "types.MappingProxyType"
        and value.arg_kinds == [ArgKind.ARG_POS]
        and isinstance(value.args[0], DictExpr | DictionaryComprehension)
        and isinstance(proper := get_proper_type(kind), Instance)
        and proper.type.fullname in {"typing.Mapping", "collections.abc.Mapping"}
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorLiteralMappingProxy", "check")
