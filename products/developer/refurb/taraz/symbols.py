"""Declarations and types mypy resolves for references, under the fullnames it gives them, and the host declarations several rules name."""

from collections.abc import Mapping
from itertools import chain
from typing import Protocol

import expression
import msgspec
from mypy.argmap import map_actuals_to_formals
from mypy.erasetype import erase_typevars
from mypy.nodes import CallExpr, Decorator, Expression, FuncDef, MemberExpr, OverloadedFuncDef, RefExpr, SymbolNode, TypeAlias, TypeInfo, Var
from mypy.subtypes import is_subtype
from mypy.typeops import try_getting_instance_fallback, type_object_type
from mypy.types import AnyType, CallableType, flatten_nested_unions, FunctionLike, get_proper_type, Instance, ProperType, Type, TypeOfAny, TypeType, UnionType
from refurb.checks.common import get_mypy_type

# --- [TYPES] ----------------------------------------------------------------------------


class Declared(Protocol):
    """Runtime class or function a rule names by its mypy fullname."""

    __module__: str
    __qualname__: str


# --- [CONSTANTS] ------------------------------------------------------------------------

TYPING = frozenset(("typing", "typing_extensions"))

# --- [OPERATIONS] -----------------------------------------------------------------------


def fullname(declared: Declared, /) -> str:
    """Fullname mypy gives a runtime class or function."""
    return f"{declared.__module__}.{declared.__qualname__}"


def special(*names: str) -> frozenset[str]:
    """Fullnames of special forms under `typing` and its backport, which declare each one apart."""
    return frozenset(f"{module}.{name}" for module in TYPING for name in names)


def typed(expression: Expression, /) -> Type | SymbolNode | None:
    """Type of an expression, or the declaration it names.

    Returns:
        The expression's type with its alias expanded, the type a decorated function or method's decorators return, or a call's return, declared where mypy leaves it untyped (a function or overload set, a method over each member of a union).
        The module, class, or alias a reference names, and `None` where nothing resolves.
    """
    match expression:
        case RefExpr(node=Decorator(var=Var(type=declared))):
            return get_proper_type(declared)
        case MemberExpr(name=name, expr=receiver) if (owner := classed(receiver)) is not None and isinstance(method := owner.get_method(name), Decorator):
            return get_proper_type(method.var.type)
        case CallExpr(callee=callee) if isinstance(called := typed(callee), CallableType):
            return get_proper_type(called.ret_type)
        case _ if isinstance(found := get_mypy_type(expression), Type):
            return get_proper_type(found)
        case CallExpr(callee=RefExpr(node=FuncDef(type=FunctionLike() as signature) | OverloadedFuncDef(type=FunctionLike() as signature))):
            return get_proper_type(UnionType.make_union([item.ret_type for item in signature.items]))
        case CallExpr(callee=MemberExpr(name=name, expr=receiver)) if isinstance(held := typed(receiver), UnionType) and (
            returned := [
                item.ret_type
                for member in map(get_proper_type, flatten_nested_unions(held.items))
                if isinstance(member, Instance)
                for method in (member.type.get_method(name),)
                for signature in (get_proper_type(method.var.type if isinstance(method, Decorator) else None if method is None else method.type),)
                if isinstance(signature, FunctionLike)
                for item in signature.items
            ]
        ):
            return get_proper_type(UnionType.make_union(returned))
        case _:
            return found


def value_type(expression: Expression, /) -> Type:
    """Value type of an expression, with unknown types represented as mypy's Any."""
    return found if isinstance(found := typed(expression), Type) else AnyType(TypeOfAny.special_form)


def classed(expression: Expression, /) -> TypeInfo | None:
    """Class of an expression's value, through the bound of a type variable and the fallback of a literal, tuple, or callable, or the class it names."""
    found = typed(expression)
    match found.item if isinstance(found, TypeType) else found:
        case TypeInfo() as info:
            return info
        case FunctionLike() as callable if callable.is_type_obj():
            return callable.type_object()
        case Type() as value if (instance := try_getting_instance_fallback(value)) is not None:
            return instance.type
        case _:
            return None


def based(expression: Expression, /, *bases: str) -> bool:
    """Whether the class of an expression's value derives from one of the named classes."""
    return (info := classed(expression)) is not None and any(map(info.has_base, bases))


def named(node: SymbolNode | None, /) -> TypeInfo | None:
    """Class a symbol names: the class itself, or the instance an alias expands to."""
    match node:
        case TypeInfo():
            return node
        case TypeAlias(target=target) if isinstance(proper := get_proper_type(target), Instance):
            return proper.type
        case _:
            return None


def formals(call: CallExpr, /) -> Mapping[int, tuple[ProperType, ...]]:
    """Members of each argument's declared type, under the first signature taking the call of a class's constructor or the function, overload set, or decorated function its callee resolves to, and empty where none takes it."""
    actuals = tuple(map(value_type, call.args))
    callee, declared = typed(call.callee), call.callee.node if isinstance(call.callee, RefExpr) else None
    signatures = next(
        (
            made.items
            for made in (
                type_object_type(callee) if isinstance(callee, TypeInfo) else callee,
                get_proper_type(declared.type) if isinstance(declared, OverloadedFuncDef | Decorator) and declared.type else None,
            )
            if isinstance(made, FunctionLike)
        ),
        (),
    )

    def taken(signature: CallableType) -> Mapping[int, tuple[ProperType, ...]]:
        mapped = map_actuals_to_formals(call.arg_kinds, call.arg_names, signature.arg_kinds, signature.arg_names, actuals.__getitem__)
        fits = sorted(chain.from_iterable(mapped)) == list(range(len(actuals))) and all(indices or not kind.is_required() for indices, kind in zip(mapped, signature.arg_kinds))
        held = {index: tuple(map(get_proper_type, flatten_nested_unions([erase_typevars(formal)]))) for indices, formal in zip(mapped, signature.arg_types) for index in indices}
        return held if fits and all(any(is_subtype(actuals[index], member) for member in members) for index, members in held.items()) else {}

    return next(filter(None, map(taken, signatures)), {})


def resolved(reference: Expression, /) -> str:
    """Fullname of the declaration a reference reaches, a member's under the class declaring it on the receiver's type, empty where neither resolves."""
    match reference:
        case RefExpr(fullname=name) if name:
            return name
        case MemberExpr(name=name, expr=receiver) if (info := classed(receiver)) is not None and (owner := info.get_containing_type_info(name)) is not None:
            return f"{owner.fullname}.{name}"
        case _:
            return ""


# --- [HOSTS] ----------------------------------------------------------------------------

STRUCT = fullname(msgspec.Struct)
EMPTY = tuple(map(fullname, (expression.Nothing, expression.Error)))

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("EMPTY", "STRUCT", "TYPING", "based", "classed", "formals", "fullname", "named", "resolved", "special", "typed", "value_type")
