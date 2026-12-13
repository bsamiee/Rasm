"""Class members holding state or behavior another declaration already owns: mutable `msgspec.Struct` records and their mutable fields, and properties forwarding a member unchanged."""

from collections.abc import MutableMapping, MutableSequence, MutableSet
import enum
import functools
import operator
import types

import msgspec
from mypy.nodes import (
    ArgKind,
    AssignmentStmt,
    Block,
    CallExpr,
    ClassDef,
    Decorator,
    DelStmt,
    Expression,
    ExpressionStmt,
    FuncDef,
    LambdaExpr,
    MemberExpr,
    MypyFile,
    NameExpr,
    Node,
    OverloadedFuncDef,
    RefExpr,
    ReturnStmt,
    Statement,
    StrExpr,
    SuperExpr,
    TypeAlias,
    Var,
)
from mypy.types import get_proper_type, Instance, OVERRIDE_DECORATOR_NAMES, TupleType, Type, TypeAliasType, UnionType, UnpackType
from refurb.checks.common import is_equivalent
from refurb.error import Error

from .findings import Finding, fullname, spelled
from .traversal import Collected

# --- [CONSTANTS] ------------------------------------------------------------------------

_STRUCT = fullname(msgspec.Struct)
_MUTABLE = tuple(f"typing.{kind.__name__}" for kind in (MutableMapping, MutableSequence, MutableSet))
_CACHED = fullname(functools.cached_property)
_PROPERTIES = frozenset((fullname(property), fullname(enum.property), fullname(types.DynamicClassAttribute), _CACHED))
_GETTER = f"{operator.__name__}.attrgetter"

# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorClassMember(Finding):
    """Class member holding state or behavior another declaration owns: a `msgspec.Struct` left mutable or a frozen one's mutable field, or a property returning a member unchanged.

    Bad:

    ```
    class Job(msgspec.Struct):
        steps: list[str]


    class Run:
        @property
        def steps(self) -> tuple[str, ...]:
            return self.job.steps
    ```

    Good:

    ```
    class Job(msgspec.Struct, frozen=True):
        steps: tuple[str, ...]
    ```
    """

    code = 112
    categories = ("class",)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _steps(function: FuncDef, /) -> tuple[Statement, ...]:
    """Statements of a function body past its docstring."""
    match function.body.body:
        case [ExpressionStmt(expr=StrExpr()), *rest]:
            return tuple(rest)
        case body:
            return tuple(body)


def _forwarded(value: Expression, owner: str, /, *, cached: bool) -> bool:
    """Whether a getter returns a member chain past its own object's attributes, a `super()` member, or a call of its own method without arguments outside a cached property."""
    match value:
        case MemberExpr(expr=NameExpr(name=name)) if name == owner:
            return False
        case SuperExpr():
            return True
        case MemberExpr(expr=NameExpr() | SuperExpr()):
            return True
        case MemberExpr(expr=MemberExpr() as inner):
            return _forwarded(inner, "", cached=cached)
        case CallExpr(callee=MemberExpr(expr=NameExpr(name=name)), args=[]) if name == owner:
            return not cached
        case _:
            return False


# --- [COMPOSITION] ----------------------------------------------------------------------


def check(node: MypyFile, errors: list[Error]) -> None:
    """Reports each mutable `msgspec.Struct` class, each field a frozen one declares as a mutable collection, and each property returning a member chain, a `super()` member, or its own method's result unchanged."""

    def accessor(statement: Statement) -> tuple[Decorator, tuple[Decorator, ...]] | None:
        """The getter of a property a class body declares, with its setter and deleter."""
        match statement:
            case Decorator(func=FuncDef(is_property=True)):
                return (statement, ())
            case OverloadedFuncDef(is_property=True, items=[Decorator() as getter, *rest]):
                return (getter, tuple(item for item in rest if isinstance(item, Decorator)))
            case _:
                return None

    def plain(target: Expression, other: Decorator) -> bool:
        """Whether a setter or deleter only assigns its value to the forwarded member or deletes it."""
        match other.func.arguments, _steps(other.func):
            case [_, value], [AssignmentStmt(lvalues=[written], rvalue=NameExpr(name=name))] if name == value.variable.name:
                return is_equivalent(written, target)
            case [_], [DelStmt(expr=deleted)]:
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

    def forwarding(statement: Statement) -> tuple[tuple[Node, str, Expression, tuple[Decorator, ...]], ...]:
        """The property a class body statement declares forwarding a member: a decorated getter alone or with plain accessors, or a property call of a forwarding getter and its docstring."""
        match statement, accessor(statement):
            case _, (Decorator(func=function, original_decorators=decorators), others) if (
                len(function.arguments) == 1
                and all(isinstance(decorator, RefExpr) and (decorator.fullname in _PROPERTIES or decorator.fullname in OVERRIDE_DECORATOR_NAMES) for decorator in decorators)
                and len(steps := _steps(function)) == 1
                and isinstance(returned := steps[0], ReturnStmt)
                and returned.expr is not None
                and _forwarded(returned.expr, function.arguments[0].variable.name, cached=any(isinstance(decorator, RefExpr) and decorator.fullname == _CACHED for decorator in decorators))
                and (not function.is_explicit_override or (isinstance(returned.expr, SuperExpr) and returned.expr.name == function.name))
            ):
                return ((function, function.name, returned.expr, others),)
            case AssignmentStmt(lvalues=[NameExpr(name=name)], rvalue=CallExpr(callee=RefExpr(fullname=callee), args=arguments, arg_kinds=kinds, arg_names=keywords)), _ if (
                callee in _PROPERTIES
                and all((index == 0 and kind is ArgKind.ARG_POS) or keyword in {"fget", "doc"} for index, (kind, keyword) in enumerate(zip(kinds, keywords)))
                and (
                    read := next(
                        (
                            getter(argument, cached=callee == _CACHED)
                            for index, (argument, kind, keyword) in enumerate(zip(arguments, kinds, keywords))
                            if (index == 0 and kind is ArgKind.ARG_POS) or keyword == "fget"
                        ),
                        None,
                    )
                )
                is not None
            ):
                return ((statement, name, read, ()),)
            case _:
                return ()

    def properties(definition: ClassDef) -> tuple[tuple[Node, str, Expression], ...]:
        return tuple((site, name, read) for statement in definition.defs.body for site, name, read, others in forwarding(statement) if all(plain(read, other) for other in others))

    def mutable(part: Type, /, *within: TypeAlias) -> bool:
        match part:
            case TypeAliasType(alias=alias) if alias is not None and alias not in within:
                return mutable(get_proper_type(part), *within, alias)
            case Instance(type=info, args=args):
                return any(info.has_base(base) for base in _MUTABLE) or (not info.has_base("functools.partial") and any(mutable(arg, *within) for arg in args))
            case TupleType(items=items) | UnionType(items=items):
                return any(mutable(item, *within) for item in items)
            case UnpackType(type=item):
                return mutable(item, *within)
            case _:
                return False

    def structs(definition: ClassDef) -> tuple[tuple[Node, str], ...]:
        """A mutable `msgspec.Struct` class, or each mutable collection field of a frozen one, frozen being the `frozen` option the first class in its resolution order sets."""
        info = definition.info
        frozen = next((isinstance(value, NameExpr) and value.fullname == "builtins.True" for base in info.mro if (value := base.defn.keywords.get("frozen")) is not None), False)
        return (
            ()
            if not info.has_base(_STRUCT) or info.fullname == _STRUCT
            else ((definition, f"`{definition.name}` leaves a `msgspec.Struct` record mutable, declare `frozen=True` or hold changing state in a slotted class"),)
            if not frozen
            else tuple(
                (statement, f"`{spelled(node, statement)}` leaves a field of a frozen `msgspec.Struct` mutable, use `tuple`, `frozenset`, or `Mapping` for collection values")
                for statement in definition.defs.body
                if isinstance(statement, AssignmentStmt) and statement.type is not None
                for target in statement.lvalues
                if isinstance(target, NameExpr) and isinstance(target.node, Var) and not target.node.is_classvar
                if mutable(statement.type)
            )
        )

    classes = tuple(found for found in Collected(node, (ClassDef,)).nodes if isinstance(found, ClassDef))
    errors.extend((
        *(ErrorClassMember.from_node(site, message) for definition in classes for site, message in structs(definition)),
        *(
            ErrorClassMember.from_node(
                site,
                f"Property `{name}` forwards `{spelled(node, read)}` unchanged, read `<owner>.<member>` or call `<owner>.<method>()` at each use with the held record a public field, or delete an override returning `super().{name}`",
            )
            for definition in classes
            for site, name, read in properties(definition)
        ),
    ))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorClassMember", "check")
