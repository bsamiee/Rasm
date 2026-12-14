"""Keyword arguments restating the literal default a same-module function or a `msgspec.Struct` field declares."""

from collections import Counter
from collections.abc import Iterable, Mapping
from functools import cache
from typing import override, Self

import msgspec
from mypy.nodes import (
    AssignmentStmt,
    BytesExpr,
    CallExpr,
    Decorator,
    Expression,
    FloatExpr,
    FuncDef,
    get_func_def,
    IndexExpr,
    IntExpr,
    MemberExpr,
    NameExpr,
    OverloadedFuncDef,
    RefExpr,
    StrExpr,
    SymbolNode,
    TypeAlias,
    TypeApplication,
    TypeInfo,
    UnaryExpr,
    Var,
)
from mypy.types import CallableType, FunctionLike, get_proper_type, Instance
from refurb.checks.common import is_bool_literal, is_equivalent, is_none_literal, stringify

from .edits import Edit
from .rules import File, Rule
from .symbols import classed, fullname, typed

# --- [CONSTANTS] ------------------------------------------------------------------------

_STRUCT = fullname(msgspec.Struct)
_FIELD = fullname(msgspec.field)

# --- [OPERATIONS] -----------------------------------------------------------------------


def _declared(assigned: Counter[Var], callee: Expression, /) -> SymbolNode | None:
    """Declaration a call reaches: its referenced symbol, the member of its receiver's type, or the function a callable variable holds where it is final or bound once, since Refurb types a rebound variable by its first binding."""

    unresolved = isinstance(callee, MemberExpr) and callee.node is None
    receiver = typed(callee.expr) if unresolved else None
    owner = receiver.type_object() if isinstance(receiver, FunctionLike) and receiver.is_type_obj() else classed(callee.expr) if unresolved else None
    symbol = (None if owner is None or (member := owner.get(callee.name)) is None else member.node) if unresolved else callee.node if isinstance(callee, RefExpr) else None
    match callee, symbol:
        case IndexExpr(analyzed=TypeApplication(expr=constructor)), _:
            return _declared(assigned, constructor)
        case _, Decorator(func=function) | OverloadedFuncDef(impl=Decorator(func=function) | (FuncDef() as function)):
            return function
        case _, Var() as variable if (variable.is_final or assigned[variable] == 1) and isinstance(signature := typed(callee), CallableType):
            return signature.type_object() if signature.is_type_obj() else get_func_def(signature)
        case _, TypeAlias(target=target, python_3_12_type_alias=False) if isinstance(named := get_proper_type(target), Instance):
            return named.type
        case _:
            return symbol


@cache
def _defaults(declared: FuncDef | TypeInfo, /) -> Mapping[str, Expression]:
    """Default of each keyword a function no subclass overrides takes, or of each field a `msgspec.Struct` holds, from the `msgspec.field` default or value the first class in resolution order assigning it states."""
    match declared:
        case FuncDef(arguments=arguments, info=info) if not info or declared.is_final or info.is_final:
            return {argument.variable.name: argument.initializer for argument in arguments if not argument.pos_only and argument.initializer is not None}
        case TypeInfo(mro=mro) if any(base.fullname == _STRUCT and base.metaclass_type == declared.metaclass_type for base in mro):
            return {
                target.name: next((argument for name, argument in zip(value.arg_names, value.args) if name == "default"), value)
                if isinstance(value := statement.rvalue, CallExpr) and isinstance(value.callee, RefExpr) and value.callee.fullname == _FIELD
                else value
                for base in reversed(mro)
                for statement in base.defn.defs.body
                if isinstance(statement, AssignmentStmt) and statement.type is not None
                for target in statement.lvalues
                if isinstance(target, NameExpr) and isinstance(target.node, Var) and not target.node.is_classvar
            }
        case _:
            return {}


def _literal(value: Expression, /) -> bool:
    return is_bool_literal(value) or is_none_literal(value) or isinstance(value.expr if isinstance(value, UnaryExpr) and value.op == "-" else value, IntExpr | FloatExpr | StrExpr | BytesExpr)


# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorRestatedDefault(Rule):
    """Keyword argument restating a literal default its callee declares in place of an omitted argument.

    Bad:

    ```
    def framed(text: str, *, width: int = 80) -> str: ...


    class Frame(msgspec.Struct, frozen=True, kw_only=True):
        width: int = 80


    framed(text, width=80)
    Frame(width=80)
    ```

    Good:

    ```
    framed(text)
    Frame()
    ```
    """

    code = 102
    categories = ("function",)

    @override
    @classmethod
    def found(cls, file: File, /) -> Iterable[Self]:
        """Reports each keyword argument restating the literal default a final or same-module function or a `msgspec.Struct` field declares."""
        functions = frozenset((
            *(found for found in file.nodes(FuncDef) if not found.is_decorated),
            *(found.func for found in file.nodes(Decorator) if not found.decorators),
        ))
        assigned = Counter(target.node for found in file.nodes(AssignmentStmt) for target in found.lvalues if isinstance(target, NameExpr) and isinstance(target.node, Var))
        return (
            cls.at(value, f"`{name}={stringify(value)}` restates the default `{declared.name}` declares, omit `{name}`", (Edit.of(value),))
            for call in file.nodes(CallExpr)
            if not any(kind.is_star() for kind in call.arg_kinds)
            for stated in (tuple((name, value) for name, value in zip(call.arg_names, call.args) if name is not None and _literal(value)),)
            if stated
            and (isinstance(declared := _declared(assigned, call.callee), TypeInfo) or (isinstance(declared, FuncDef) and declared in functions))
            for name, value in stated
            if is_equivalent(value, _defaults(declared).get(name))
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorRestatedDefault",)
