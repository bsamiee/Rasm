"""Declarations and types mypy resolves for references, under the fullnames it gives them."""

from typing import Protocol

from mypy.nodes import CallExpr, Decorator, Expression, MemberExpr, RefExpr, SymbolNode, TypeInfo, Var
from mypy.typeops import try_getting_instance_fallback
from mypy.types import CallableType, FunctionLike, get_proper_type, Type, TypeType
from refurb.checks.common import get_mypy_type

# --- [TYPES] ----------------------------------------------------------------------------


class Declared(Protocol):
    """Runtime class or function a rule names by its mypy fullname."""

    __module__: str
    __qualname__: str


# --- [OPERATIONS] -----------------------------------------------------------------------


def fullname(declared: Declared, /) -> str:
    """Fullname mypy gives a runtime class or function."""
    return f"{declared.__module__}.{declared.__qualname__}"


def typed(expression: Expression, /) -> Type | SymbolNode | None:
    """Type of an expression with its alias expanded, the type a decorated function or method's decorators return and the type a call to it returns, or the module, class, or alias it names."""
    match expression:
        case RefExpr(node=Decorator(var=Var(type=declared))):
            return get_proper_type(declared)
        case MemberExpr(name=name, expr=receiver) if (owner := classed(receiver)) is not None and isinstance(method := owner.get_method(name), Decorator):
            return get_proper_type(method.var.type)
        case CallExpr(callee=callee) if isinstance(called := typed(callee), CallableType):
            return get_proper_type(called.ret_type)
        case _:
            return get_proper_type(found) if isinstance(found := get_mypy_type(expression), Type) else found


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


def resolved(reference: Expression, /) -> str:
    """Fullname of the declaration a reference reaches, a member's under the class declaring it on the receiver's type, empty where neither resolves."""
    match reference:
        case RefExpr(fullname=name) if name:
            return name
        case MemberExpr(name=name, expr=receiver) if (info := classed(receiver)) is not None and (owner := info.get_containing_type_info(name)) is not None:
            return f"{owner.fullname}.{name}"
        case _:
            return ""


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("classed", "fullname", "resolved", "typed")
