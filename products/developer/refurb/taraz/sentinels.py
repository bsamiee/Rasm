"""Sentinels marking absence by identity."""

from collections.abc import Iterable
from itertools import chain
from typing import override, Self

from mypy.nodes import (
    AssignmentStmt,
    CallExpr,
    Decorator,
    EllipsisExpr,
    Expression,
    ExpressionStmt,
    FuncDef,
    ListExpr,
    NameExpr,
    OverloadedFuncDef,
    PassStmt,
    RefExpr,
    Statement,
    StrExpr,
    TupleExpr,
    TypeInfo,
)
from mypy.types import CallableType, get_proper_type, Instance, NoneType, TupleType, Type, UnionType

from .rules import File, Rule
from .traversal import bound, descended, walked

# --- [CONSTANTS] ------------------------------------------------------------------------

_MARKERS = frozenset(f"__{name}__" for name in ("repr", "str", "format", "bool", "copy", "deepcopy", "reduce", "reduce_ex", "new", "init_subclass"))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _parts(declaration: Type, /) -> tuple[Type, ...]:
    """Types a declared type holds, an alias left unexpanded as it may name itself."""
    match declaration:
        case Instance(args=items) | UnionType(items=items) | TupleType(items=items):
            return tuple(items)
        case CallableType(arg_types=items, ret_type=returned):
            return (*items, returned)
        case _:
            return ()


def _marking(statement: Statement, /) -> bool:
    """Whether a class body statement declares a marker alone: `pass`, a docstring, `...`, `__slots__`, or an identity dunder."""
    match statement:
        case PassStmt() | ExpressionStmt(expr=StrExpr() | EllipsisExpr()):
            return True
        case AssignmentStmt(lvalues=targets):
            return all(isinstance(target, NameExpr) and target.name == "__slots__" for target in targets)
        case FuncDef(name=name) | Decorator(name=name) | OverloadedFuncDef(name=name):
            return name in _MARKERS
        case _:
            return False


# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorIdentitySentinel(Rule):
    """Binding of `object()` or a marker class instance that callers compare by identity to learn a value is absent.

    Bad:

    ```
    _MISSING = object()
    ```

    Good:

    ```
    def named(key: str) -> Option[Row]: ...
    ```
    """

    code = 123
    categories = ("readability",)

    @override
    @classmethod
    def found(cls, file: File, /) -> Iterable[Self]:
        """Reports each module or class binding whose value, or one branch of it, is a sentinel, less instances of a class the module declares optional."""
        functions = file.nodes(FuncDef)

        def optional() -> frozenset[TypeInfo]:
            declared = (
                *chain.from_iterable((*function.type.arg_types, function.type.ret_type) for function in functions if isinstance(function.type, CallableType)),
                *(found.type for found in file.nodes(AssignmentStmt) if found.type is not None),
            )
            return frozenset(
                member.type
                for proper in map(get_proper_type, descended(declared, _parts))
                if isinstance(proper, UnionType) and any(isinstance(get_proper_type(item), NoneType) for item in proper.items)
                for member in map(get_proper_type, proper.items)
                if isinstance(member, Instance)
            )

        def marker(info: TypeInfo) -> bool:
            definition = info.defn
            return (
                info.module_name == file.tree.fullname
                and not definition.keywords
                and definition.metaclass is None
                and all(isinstance(base, RefExpr) and base.fullname == "builtins.object" for base in definition.base_type_exprs)
                and all(map(_marking, definition.defs.body))
                and info not in optional()
            )

        def sentinel(value: Expression) -> bool:
            match value:
                case CallExpr(callee=RefExpr(fullname="builtins.object"), args=[]):
                    return True
                case CallExpr(callee=NameExpr(node=TypeInfo() as info), args=[]):
                    return marker(info)
                case _:
                    return False

        def binding(found: AssignmentStmt) -> tuple[tuple[Expression, tuple[Expression, ...]], ...]:
            match found:
                case AssignmentStmt(lvalues=[NameExpr() as target, *_], rvalue=value):
                    return ((target, (value,)),)
                case AssignmentStmt(lvalues=[(TupleExpr() | ListExpr()) as target], rvalue=TupleExpr(items=items) | ListExpr(items=items)):
                    return ((target, tuple(items)),)
                case _:
                    return ()

        marked = tuple((found, target) for found in file.nodes(AssignmentStmt) for target, values in binding(found) if any(map(sentinel, bound(values))))
        local = frozenset(chain.from_iterable(walked(function.body, AssignmentStmt) for function in (functions if marked else ())))
        return (
            cls.at(found, f"`{file.line(target)}` is a sentinel that marks absence by identity, use `Option[<T>]` with `Nothing`, and `<T> | None` or `UnsetType = UNSET` on fields msgspec decodes")
            for found, target in marked
            if found not in local
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorIdentitySentinel",)
