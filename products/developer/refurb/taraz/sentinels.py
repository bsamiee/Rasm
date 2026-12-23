"""Sentinels marking absence by identity."""

from collections.abc import Iterable
from itertools import chain, pairwise
from typing import override, Self

from mypy.nodes import (
    AssignmentStmt,
    CallExpr,
    ComparisonExpr,
    Decorator,
    EllipsisExpr,
    Expression,
    ExpressionStmt,
    FuncDef,
    NameExpr,
    OverloadedFuncDef,
    PassStmt,
    RefExpr,
    Statement,
    StrExpr,
    TypeInfo,
)
from mypy.types import CallableType, get_proper_type, Instance, NoneType, TupleType, Type, UnionType

from refurb_taraz.modules import Module
from refurb_taraz.rules import Rule
from refurb_taraz.traversal import bound, descended

# --- [VALUES] ---------------------------------------------------------------------------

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


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


class ErrorIdentitySentinel(Rule):
    """Binding of `object()` or a marker class instance that callers compare by identity to learn a value is absent.

    Bad:

    ```
    _MISSING = object()
    ```

    Good:

    ```
    def named(key: str) -> Option[Row]: ...


    KEEP = sentinel("KEEP")
    ```
    """

    code = 123
    categories = ("readability",)

    @override
    @classmethod
    def found(cls, file: Module, /) -> Iterable[Self]:
        """Reports identity comparisons against module and class bindings that mark absence."""
        declared = (
            *chain.from_iterable((*function.type.arg_types, function.type.ret_type) for function in file.nodes(FuncDef) if isinstance(function.type, CallableType)),
            *(found.type for found in file.nodes(AssignmentStmt) if found.type is not None),
        )
        optional = frozenset(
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
                and info not in optional
            )

        def sentinel(value: Expression) -> bool:
            match value:
                case CallExpr(callee=RefExpr(fullname="builtins.object"), args=[]):
                    return True
                case CallExpr(callee=NameExpr(node=TypeInfo() as info), args=[]):
                    return marker(info)
                case _:
                    return False

        compared = frozenset(
            operand.node
            for found in file.nodes(ComparisonExpr)
            for operation, operands in zip(found.operators, pairwise(found.operands), strict=True)
            if operation in {"is", "is not"}
            for operand in operands
            if isinstance(operand, RefExpr) and operand.node is not None
        )
        return (
            cls.at(
                found,
                f'`{file.line(target)}` is a sentinel that marks absence by identity, use `sentinel("<NAME>")` where `None` is a value the binding holds, `Option[<T>]` with `Nothing`, and `<T> | None` or `UnsetType = UNSET` on fields msgspec decodes'
                if file.version >= (3, 15)
                else f"`{file.line(target)}` is a sentinel that marks absence by identity, use `Option[<T>]` with `Nothing`, and `<T> | None` or `UnsetType = UNSET` on fields msgspec decodes",
            )
            for found, target, value in file.bindings
            if value is not None and isinstance(target, NameExpr) and target.node in compared and found in file.outer and any(map(sentinel, bound((value,))))
        )
