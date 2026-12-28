"""Properties forwarding a member another object already holds."""

from collections.abc import Container, Iterable, Iterator
import enum
import functools
from itertools import chain
import operator
import types
from typing import override, Self

from mypy.nodes import (
    ArgKind,
    AssignmentStmt,
    Block,
    CallExpr,
    ClassDef,
    Context,
    Decorator,
    DelStmt,
    Expression,
    FuncDef,
    LambdaExpr,
    MemberExpr,
    NameExpr,
    OverloadedFuncDef,
    RefExpr,
    ReturnStmt,
    Statement,
    StrExpr,
    SuperExpr,
    TypeInfo,
)
from mypy.types import CallableType, get_proper_type, Instance, OVERRIDE_DECORATOR_NAMES, TupleType, Type, TypeAliasType, UnionType
from refurb.checks.common import is_equivalent

from refurb_taraz.modules import Module
from refurb_taraz.rules import Rule
from refurb_taraz.symbols import classed, fullname
from refurb_taraz.traversal import steps

# --- [VALUES] ---------------------------------------------------------------------------

_CACHED = fullname(functools.cached_property)
_PROPERTIES = frozenset((fullname(property), fullname(enum.property), fullname(types.DynamicClassAttribute), _CACHED))
_GETTER = f"{operator.__name__}.attrgetter"

# --- [OPERATIONS] -----------------------------------------------------------------------


def _forwarded(value: Expression, owner: str, /, *, cached: bool) -> bool:
    """Whether a getter returns a member chain past its own object's attributes, a `super()` member, or a call of its own method without arguments outside a cached property."""
    match value:
        case MemberExpr(expr=NameExpr(name=name)) if name == owner:
            return False
        case SuperExpr() | MemberExpr(expr=NameExpr() | SuperExpr()):
            return True
        case MemberExpr(expr=MemberExpr() as inner):
            return _forwarded(inner, "", cached=cached)
        case CallExpr(callee=MemberExpr(expr=NameExpr(name=name)), args=[]) if name == owner:
            return not cached
        case _:
            return False


def _named(value: Expression, owner: str, name: str, modules: Container[str], /) -> bool:
    """Whether a getter names what a member of a library value its own object holds means there, as `key` does for `self.path.stem`."""
    match value:
        case MemberExpr(name=read, expr=MemberExpr(expr=NameExpr(name=holder)) as held) if holder == owner and read != name:
            return (info := classed(held)) is not None and info.module_name not in modules
        case _:
            return False


def _unions(part: Type | None, /) -> Iterator[frozenset[TypeInfo]]:
    """Classes each union within a type holds side by side, a recursive alias left closed."""
    match part:
        case UnionType(items=items):
            return chain((frozenset(member.type for member in map(get_proper_type, items) if isinstance(member, Instance)),), chain.from_iterable(map(_unions, items)))
        case TypeAliasType(is_recursive=False):
            return _unions(get_proper_type(part))
        case Instance(args=parts) | TupleType(items=parts):
            return chain.from_iterable(map(_unions, parts))
        case CallableType(arg_types=arguments, ret_type=answer):
            return chain.from_iterable(map(_unions, (*arguments, answer)))
        case _:
            return iter(())


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


class ErrorForwardingProperty(Rule):
    """Property returning a member another object holds, unchanged, so one value has two names.

    A property that gives a member of a held library value the name it has in the project (`key` for `self.path.stem`) states what the library cannot and passes.
    One that gives its class the member another class declares passes where a function of the module takes or returns either, as its readers ask both for one name.

    Bad:

    ```
    class Run:
        @property
        def steps(self) -> tuple[str, ...]:
            return self.job.steps
    ```

    Good:

    ```
    run.job.steps
    ```
    """

    code = 122
    categories = ("class",)

    @override
    @classmethod
    def found(cls, file: Module, /) -> Iterable[Self]:
        """Reports each property returning a member chain, a `super()` member, or its own method's result, its setter and deleter as plain."""

        def plain(target: Expression, accessor: Decorator) -> bool:
            """Whether a setter or deleter only assigns its value to the forwarded member or deletes it."""
            match accessor.func.arguments, steps(accessor.func):
                case [_, value], (AssignmentStmt(lvalues=[written], rvalue=NameExpr(name=name)),) if name == value.variable.name:
                    return is_equivalent(written, target)
                case [_], (DelStmt(expr=deleted),):
                    return is_equivalent(deleted, target)
                case _:
                    return False

        def getter(value: Expression, *, cached: bool) -> Expression | None:
            """The member a property call's getter returns: a lambda of one parameter forwarding it, or `operator.attrgetter` of a dotted path."""
            match value:
                case LambdaExpr(arguments=[parameter], body=Block(body=[ReturnStmt(expr=Expression() as returned)])) if _forwarded(returned, parameter.variable.name, cached=cached):
                    return returned
                case CallExpr(callee=RefExpr(fullname=name), args=[StrExpr(value=path) as read], arg_kinds=[ArgKind.ARG_POS]) if name == _GETTER and "." in path:
                    return read
                case _:
                    return None

        unions = tuple(chain.from_iterable(_unions(function.type) for function in file.nodes(FuncDef)))

        def forwarding(statement: Statement) -> tuple[tuple[Context, str, Expression], ...]:
            """The property a class body statement declares forwarding a member: a decorated getter alone or with plain accessors, or a property call of a forwarding getter and its docstring."""
            match statement:
                case Decorator(func=FuncDef(is_property=True) as function, original_decorators=decorators):
                    others: tuple[Decorator, ...] = ()
                case OverloadedFuncDef(is_property=True, items=[Decorator(func=function, original_decorators=decorators), *rest]):
                    others = tuple(item for item in rest if isinstance(item, Decorator))
                case AssignmentStmt(lvalues=[NameExpr(name=name)], rvalue=CallExpr(callee=RefExpr(fullname=callee), args=arguments, arg_kinds=kinds, arg_names=keywords)) if callee in _PROPERTIES:
                    slots = tuple("fget" if index == 0 and kind is ArgKind.ARG_POS else keyword for index, (kind, keyword) in enumerate(zip(kinds, keywords)))
                    read = next((getter(argument, cached=callee == _CACHED) for argument, slot in zip(arguments, slots) if slot == "fget"), None)
                    return ((statement, name, read),) if read is not None and {"fget", "doc"}.issuperset(slots) else ()
                case _:
                    return ()
            match function.arguments, steps(function):
                case [parameter], (ReturnStmt(expr=Expression() as returned),) if (
                    all(isinstance(decorator, RefExpr) and (decorator.fullname in _PROPERTIES or decorator.fullname in OVERRIDE_DECORATOR_NAMES) for decorator in decorators)
                    and _forwarded(returned, parameter.variable.name, cached=any(isinstance(decorator, RefExpr) and decorator.fullname == _CACHED for decorator in decorators))
                    and not _named(returned, parameter.variable.name, function.name, file.project.modules)
                    and not any(function.info in union and any(function.name in other.names for other in union - {function.info}) for union in unions)
                    and (not function.is_explicit_override or (isinstance(returned, SuperExpr) and returned.name == function.name))
                    and all(plain(returned, other) for other in others)
                ):
                    return ((function, function.name, returned),)
                case _:
                    return ()

        return (
            cls.at(
                site,
                f"Property `{name}` forwards `{file.line(read)}` unchanged, read `<owner>.<member>` or call `<owner>.<method>()` at each use with the held record a public field, or delete an override returning `super().{name}`",
            )
            for definition in file.nodes(ClassDef)
            for statement in definition.defs.body
            for site, name, read in forwarding(statement)
        )
