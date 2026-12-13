"""`Result` errors typed as `str`, `Exception`, or `BaseException`, and values iterated while they can hold `Nothing` or `Error`."""

from functools import cache
from itertools import chain, repeat

import expression
from mypy.argmap import map_actuals_to_formals
from mypy.erasetype import erase_typevars
from mypy.maptype import map_instance_to_supertype
from mypy.nodes import (
    ArgKind,
    AssignmentStmt,
    CallExpr,
    ComparisonExpr,
    Decorator,
    DictionaryComprehension,
    Expression,
    ForStmt,
    FuncDef,
    GeneratorExpr,
    ListExpr,
    MypyFile,
    Node,
    OverloadedFuncDef,
    RefExpr,
    StarExpr,
    TupleExpr,
    TypeAlias,
    TypeInfo,
    YieldFromExpr,
)
from mypy.subtypes import is_subtype
from mypy.typeops import type_object_type
from mypy.types import AnyType, CallableType, flatten_nested_unions, FunctionLike, get_proper_type, Instance, is_named_instance, TupleType, Type, TypeAliasType, TypeOfAny, UnionType, UnpackType
from refurb.checks.common import get_mypy_type, stringify
from refurb.error import Error

from .findings import Finding, fullname
from .traversal import Collected

# --- [CONSTANTS] ------------------------------------------------------------------------

_EMPTY = tuple(map(fullname, (expression.Nothing, expression.Error)))
_REJECTED = frozenset(map(fullname, (str, Exception, BaseException)))

# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorMisusedExpression(Finding):
    """`Result` error typed as `str`, `Exception`, or `BaseException` in place of the package fault, or a value iterated while it can hold `Nothing` or `Error` in place of a read through its members.

    Bad:

    ```
    def parsed(text: str) -> Result[int, str]: ...


    keywords = dict(zip(("icon_value",), value))
    ```

    Good:

    ```
    def parsed(text: str) -> Result[int, Faults]: ...


    keywords = dict(zip(("icon_value",), value.to_list()))
    ```
    """

    code = 101
    categories = ("expression",)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _typed(expression: Expression, /) -> Type:
    """Type refurb's `get_mypy_type` resolves for an expression, `Any` where it resolves a symbol or nothing."""
    return found if isinstance(found := get_mypy_type(expression), Type) else AnyType(TypeOfAny.special_form)


@cache
def _faults(declared: TypeAlias | FuncDef | Type, /, *within: Type) -> tuple[TypeInfo, ...]:
    """Rejected types in the error a declaration states, less those an alias it names reports itself, `within` holding each type entered since that error."""
    match declared, within:
        case (
            TypeAlias(target=returned)
            | FuncDef(type=CallableType(ret_type=Instance(args=[_, _, returned])), is_coroutine=True, is_async_generator=False)
            | FuncDef(type=CallableType(ret_type=returned)),
            _,
        ):
            return _faults(returned)
        case TypeAliasType(alias=TypeAlias(target=target)) as named, ():
            owned = _faults(get_proper_type(target))
            return tuple(info for info in _faults(get_proper_type(named)) if info not in owned)
        case TypeAliasType() as named, _ if named not in within:
            return _faults(get_proper_type(named), *within, named)
        case Instance(type=info, args=[error]) as owner, () if info.fullname in _EMPTY:
            return _faults(error, owner)
        case Instance(type=info), (_, *_) if info.fullname in _REJECTED:
            return (info,)
        case (UnionType(items=parts), _) | (TupleType(items=parts) | Instance(type=TypeInfo(fullname="builtins.tuple"), args=parts), (_, *_)):
            return tuple(dict.fromkeys(chain.from_iterable(_faults(part, *within) for part in parts)))
        case UnpackType(type=part), _:
            return _faults(part, *within)
        case _:
            return ()


def _held(found: Type, /) -> tuple[TypeInfo, ...]:
    return tuple(item.type for item in map(get_proper_type, flatten_nested_unions([found])) if is_named_instance(item, _EMPTY))


def _iterating(info: TypeInfo, /) -> bool:
    return info.is_protocol and "__iter__" in info.protocol_members


def _element(found: Type, /) -> Type:
    match get_proper_type(found):
        case (Instance() as instance) | TupleType(partial_fallback=instance):
            return next((map_instance_to_supertype(instance, base).args[0] for base in instance.type.mro if _iterating(base) and base.type_vars), AnyType(TypeOfAny.special_form))
        case _:
            return AnyType(TypeOfAny.special_form)


def _unpacked(target: Expression, source: Expression | Type, /) -> tuple[tuple[Expression, Type], ...]:
    operand, found = (source, _typed(source)) if isinstance(source, Expression) else (target, source)
    match target, source if isinstance(source, TupleExpr | ListExpr) else get_proper_type(found):
        case ((TupleExpr(items=items) | ListExpr(items=items)), _) if any(isinstance(item, StarExpr) for item in items):
            return ((operand, found),)
        case ((TupleExpr(items=items) | ListExpr(items=items)), (TupleExpr(items=parts) | ListExpr(items=parts) | TupleType(items=parts))) if len(parts) == len(items):
            return ((operand, found), *chain.from_iterable(map(_unpacked, items, parts)))
        case ((TupleExpr(items=items) | ListExpr(items=items)), _):
            return ((operand, found), *chain.from_iterable(map(_unpacked, items, repeat(_element(found)))))
        case _:
            return ()


def _operands(node: Node, /) -> tuple[tuple[Expression, Type], ...]:
    """Operands one construct iterates, each with its type, a call's being each argument its matched signature takes as an iterable, a class's constructor or the function, overload set, or decorated function the callee resolves to."""
    match node:
        case StarExpr(expr=sequence) | YieldFromExpr(expr=sequence):
            return ((sequence, _typed(sequence)),)
        case ForStmt(index=target, expr=sequence, is_async=False):
            return ((sequence, found := _typed(sequence)), *_unpacked(target, _element(found)))
        case GeneratorExpr(indices=targets, sequences=sequences, is_async=asynchronous) | DictionaryComprehension(indices=targets, sequences=sequences, is_async=asynchronous):
            return tuple(
                chain.from_iterable(((sequence, found := _typed(sequence)), *_unpacked(target, _element(found))) for target, sequence, waited in zip(targets, sequences, asynchronous) if not waited)
            )
        case AssignmentStmt(lvalues=targets, rvalue=value):
            return tuple(chain.from_iterable(map(_unpacked, targets, repeat(value))))
        case ComparisonExpr(operators=operators, operands=[_, *rights]):
            return tuple((right, _typed(right)) for operator, right in zip(operators, rights) if operator in {"in", "not in"})
        case CallExpr(args=arguments, arg_kinds=kinds, arg_names=names, callee=callee) if any(map(_held, actuals := tuple(map(_typed, arguments)))):
            resolved = get_mypy_type(callee)
            signatures = next(
                (
                    made.items
                    for made in (
                        *((type_object_type(resolved),) if isinstance(resolved, TypeInfo) else ()),
                        *((get_proper_type(resolved),) if isinstance(resolved, Type) else ()),
                        *(
                            (get_proper_type(callee.node.type),)
                            if isinstance(callee, RefExpr) and isinstance(callee.node, OverloadedFuncDef | Decorator) and isinstance(callee.node.type, Type)
                            else ()
                        ),
                    )
                    if isinstance(made, FunctionLike)
                ),
                [],
            )
            selected = next(
                (
                    formals
                    for signature in signatures
                    for mapped in (map_actuals_to_formals(kinds, names, signature.arg_kinds, signature.arg_names, actuals.__getitem__),)
                    if sorted(chain.from_iterable(mapped)) == list(range(len(actuals))) and all(indices or not kind.is_required() for indices, kind in zip(mapped, signature.arg_kinds))
                    for formals in (
                        {
                            index: tuple(member for member in map(get_proper_type, flatten_nested_unions([erase_typevars(formal)])) if is_subtype(actuals[index], member))
                            for indices, formal in zip(mapped, signature.arg_types)
                            for index in indices
                        },
                    )
                    if all(formals.values())
                ),
                {},
            )
            return tuple(
                (argument, actual)
                for index, (argument, actual, kind) in enumerate(zip(arguments, actuals, kinds))
                if kind is ArgKind.ARG_STAR or (index in selected and all(isinstance(member, Instance) and _iterating(member.type) for member in selected[index]))
            )
        case _:
            return ()


# --- [COMPOSITION] ----------------------------------------------------------------------


def check(node: MypyFile, errors: list[Error]) -> None:
    """Reports each `Result` declaring a text or exception error type, and each operand iterated while it can hold `Nothing` or `Error`.

    A coroutine declares the result its awaitable returns, a type alias the type it names.
    """
    operands = dict(chain.from_iterable(map(_operands, Collected(node, (ForStmt, GeneratorExpr, DictionaryComprehension, StarExpr, AssignmentStmt, ComparisonExpr, CallExpr, YieldFromExpr)).nodes)))
    errors.extend((
        *(
            ErrorMisusedExpression.from_node(declaration, f"`{declaration.name}` declares `{untyped.name}` as `Result` error type, declare the package fault type")
            for _, symbol, _ in node.local_definitions()
            for definition in ((*symbol.node.items, symbol.node.impl) if isinstance(symbol.node, OverloadedFuncDef) else (symbol.node,))
            for declaration in (definition.func if isinstance(definition, Decorator) else definition,)
            if isinstance(declaration, TypeAlias | FuncDef)
            for untyped in _faults(declaration)
        ),
        *(
            ErrorMisusedExpression.from_node(operand, f"`{stringify(operand)}` can hold `{info.name}`, whose iteration raises `EffectError`, read the value through its members or a pattern")
            for operand, found in operands.items()
            for info in _held(found)[:1]
        ),
    ))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorMisusedExpression", "check")
