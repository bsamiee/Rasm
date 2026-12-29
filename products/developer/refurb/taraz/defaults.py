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
from mypy.types import CallableType
from refurb.checks.common import is_bool_literal, is_equivalent, is_none_literal, stringify

from refurb_taraz.edits import Edit
from refurb_taraz.modules import Module
from refurb_taraz.rules import Rule
from refurb_taraz.symbols import classed, fullname, named, STRUCT, typed

# --- [VALUES] ---------------------------------------------------------------------------

_FIELD = fullname(msgspec.field)

# --- [OPERATIONS] -----------------------------------------------------------------------


def _declared(written: Counter[SymbolNode | None], callee: Expression, /) -> SymbolNode | None:
    """Declaration a call reaches: its referenced symbol, the member of its receiver's type, or the function a callable variable holds where it is final or bound once, since Refurb types a rebound variable by its first binding."""
    match callee:
        case IndexExpr(analyzed=TypeApplication(expr=constructor)):
            return _declared(written, constructor)
        case MemberExpr(node=None, expr=receiver, name=name) if (owner := classed(receiver)) is not None and (member := owner.get(name)) is not None:
            symbol = member.node
        case RefExpr():
            symbol = callee.node
        case _:
            return None
    match symbol:
        case Decorator(func=function) | OverloadedFuncDef(impl=Decorator(func=function) | (FuncDef() as function)):
            return function
        case Var() as variable if (variable.is_final or written[variable] == 1) and isinstance(signature := typed(callee), CallableType):
            return signature.type_object() if signature.is_type_obj() else get_func_def(signature)
        case TypeAlias(python_3_12_type_alias=False) as alias if (info := named(alias)) is not None:
            return info
        case _:
            return symbol


def _defaults(declared: FuncDef | TypeInfo, /) -> Mapping[str, Expression]:
    """Default of each keyword a function no subclass overrides takes, or of each field a `msgspec.Struct` holds, from the `msgspec.field` default or value the first class in resolution order assigning it states."""
    match declared:
        case FuncDef(arguments=arguments, info=info) if not info or declared.is_final or info.is_final:
            return {argument.variable.name: argument.initializer for argument in arguments if not argument.pos_only and argument.initializer is not None}
        case TypeInfo(mro=mro) if any(base.fullname == STRUCT and base.metaclass_type == declared.metaclass_type for base in mro):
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


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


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
    def found(cls, file: Module, /) -> Iterable[Self]:
        """Reports each keyword argument restating the literal default a final or same-module function or a `msgspec.Struct` field declares."""
        defaults = cache(_defaults)
        functions = frozenset((*(found for found in file.nodes(FuncDef) if not found.is_decorated), *(found.func for found in file.nodes(Decorator) if not found.decorators)))
        return (
            cls.at(value, f"`{name}={stringify(value)}` restates the default `{declared.name}` declares, omit `{name}`", (Edit.of(value),))
            for call in file.nodes(CallExpr)
            if not any(kind.is_star() for kind in call.arg_kinds)
            for stated in (
                tuple(
                    (name, value)
                    for name, value in zip(call.arg_names, call.args)
                    if name is not None
                    and (
                        is_bool_literal(value)
                        or is_none_literal(value)
                        or isinstance(value.expr if isinstance(value, UnaryExpr) and value.op == "-" else value, IntExpr | FloatExpr | StrExpr | BytesExpr)
                    )
                ),
            )
            if stated and (isinstance(declared := _declared(file.written, call.callee), TypeInfo) or (isinstance(declared, FuncDef) and declared in functions))
            for name, value in stated
            if is_equivalent(value, defaults(declared).get(name))
        )
