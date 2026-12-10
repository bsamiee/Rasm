"""Keyword arguments restating the literal default a same-module function or a `msgspec.Struct` field declares."""

from collections import Counter, defaultdict
from functools import cache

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
    MypyFile,
    NameExpr,
    Node,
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
from mypy.types import CallableType, FunctionLike, get_proper_type, Instance, Type
from refurb.checks.common import extract_typeinfo, get_mypy_type, is_bool_literal, is_equivalent, is_none_literal, stringify
from refurb.error import Error
from refurb.settings import Settings
from refurb.visitor import RefurbVisitor

from rasm_refurb._findings import fullname, RasmError
from rasm_refurb._loops import Traverser

# --- [CONSTANTS] ------------------------------------------------------------------------

_STRUCT = fullname(msgspec.Struct)
_FIELD = fullname(msgspec.field)

# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorRestatedDefaultError(RasmError):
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


# --- [SERVICES] -------------------------------------------------------------------------


class _Walk(RefurbVisitor, Traverser):
    """Undecorated functions of one module, its keyword calls, and the times each variable is bound."""

    def __init__(self) -> None:
        """Registers the reader on every construct that declares, calls, or binds."""
        super().__init__(defaultdict(list, {kind: [self.record] for kind in (FuncDef, Decorator, CallExpr, AssignmentStmt)}), Settings())
        self.functions: set[FuncDef] = set()
        self.calls: list[CallExpr] = []
        self.assigned: Counter[Var] = Counter()

    def record(self, node: Node, _errors: list[Error]) -> None:
        """Holds the function one construct declares undecorated, the call it makes by keyword, or the variables it binds."""
        match node:
            case (FuncDef(is_decorated=False) as function) | Decorator(decorators=[], func=function):
                self.functions.add(function)
            case CallExpr(arg_names=names) if any(names):
                self.calls.append(node)
            case AssignmentStmt(lvalues=targets):
                self.assigned.update(target.node for target in targets if isinstance(target, NameExpr) and isinstance(target.node, Var))
            case _:
                pass


# --- [OPERATIONS] -----------------------------------------------------------------------


def _declared(assigned: Counter[Var], callee: Expression, /) -> SymbolNode | None:
    """Declaration a call reaches: its referenced symbol, the member of the receiver type refurb's `get_mypy_type` resolves, or the function a callable variable holds where it is final or bound once, since refurb types a rebound variable by its first binding."""
    match callee:
        case IndexExpr(analyzed=TypeApplication(expr=constructor)):
            return _declared(assigned, constructor)
        case MemberExpr(expr=receiver, name=name, node=None):
            found = get_mypy_type(receiver)
            proper = get_proper_type(found) if isinstance(found, Type) else found
            owner = proper.type_object() if isinstance(proper, FunctionLike) and proper.is_type_obj() else extract_typeinfo(proper)
            symbol = None if owner is None or (member := owner.get(name)) is None else member.node
        case RefExpr(node=symbol):
            pass
        case _:
            return None
    match symbol:
        case Decorator(func=function) | OverloadedFuncDef(impl=Decorator(func=function) | (FuncDef() as function)):
            return function
        case Var() if (symbol.is_final or assigned[symbol] == 1) and isinstance(signature := get_mypy_type(callee), CallableType):
            return signature.type_object() if signature.is_type_obj() else get_func_def(signature)
        case TypeAlias(target=target, python_3_12_type_alias=False) if isinstance(named := get_proper_type(target), Instance):
            return named.type
        case _:
            return symbol


@cache
def _defaults(declared: FuncDef | TypeInfo, /) -> dict[str, Expression]:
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


# --- [COMPOSITION] ----------------------------------------------------------------------


def check(node: MypyFile, errors: list[Error]) -> None:
    """Reports each keyword argument restating the literal default a final or same-module function or a `msgspec.Struct` field declares."""
    walk = _Walk()
    walk.accept(node)
    errors.extend(
        ErrorRestatedDefaultError.from_node(value, f"`{name}={stringify(value)}` restates the default `{declared.name}` declares, omit `{name}`")
        for call in walk.calls
        if isinstance(declared := _declared(walk.assigned, call.callee), TypeInfo) or (isinstance(declared, FuncDef) and declared in walk.functions)
        for name, value in zip(call.arg_names, call.args)
        if name is not None
        and (is_bool_literal(value) or is_none_literal(value) or isinstance(value.expr if isinstance(value, UnaryExpr) and value.op == "-" else value, IntExpr | FloatExpr | StrExpr | BytesExpr))
        and is_equivalent(value, _defaults(declared).get(name))
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorRestatedDefaultError", "check")
