"""`Result` errors typed as `str`, `Exception`, or `BaseException`, and values iterated while they can hold `Nothing` or `Error`."""

from collections import defaultdict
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
)
from mypy.subtypes import is_subtype
from mypy.typeops import type_object_type
from mypy.types import AnyType, CallableType, flatten_nested_unions, FunctionLike, get_proper_type, Instance, is_named_instance, TupleType, Type, TypeAliasType, TypeOfAny, UnionType, UnpackType
from refurb.checks.common import get_mypy_type, stringify
from refurb.error import Error
from refurb.settings import Settings
from refurb.visitor import RefurbVisitor

from rasm_refurb._findings import fullname, RasmError
from rasm_refurb._loops import Traverser

# --- [CONSTANTS] ------------------------------------------------------------------------

_EMPTY = tuple(map(fullname, (expression.Nothing, expression.Error)))
_REJECTED = frozenset(map(fullname, (str, Exception, BaseException)))

# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorMisusedExpressionError(RasmError):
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


# --- [SERVICES] -------------------------------------------------------------------------


class _Walk(RefurbVisitor, Traverser):
    """Iterated operands of one module, each with the type refurb resolves for it."""

    def __init__(self) -> None:
        """Registers the operand reader on every construct that iterates."""
        super().__init__(defaultdict(list, {kind: [self.record] for kind in (ForStmt, GeneratorExpr, DictionaryComprehension, StarExpr, AssignmentStmt, ComparisonExpr, CallExpr)}), Settings())
        self.operands: dict[Expression, Type] = {}

    def record(self, node: Node, _errors: list[Error]) -> None:
        """Holds the operands one construct iterates, a call's being each argument its matched signature takes as an iterable."""
        match node:
            case StarExpr(expr=sequence):
                self.operands[sequence] = _typed(sequence)
            case ForStmt(index=target, expr=sequence, is_async=False):
                self.operands.update(((sequence, found := _typed(sequence)), *_unpacked(target, _element(found))))
            case GeneratorExpr(indices=targets, sequences=sequences, is_async=asynchronous) | DictionaryComprehension(indices=targets, sequences=sequences, is_async=asynchronous):
                self.operands.update(
                    chain.from_iterable(
                        ((sequence, found := _typed(sequence)), *_unpacked(target, _element(found))) for target, sequence, waited in zip(targets, sequences, asynchronous) if not waited
                    )
                )
            case AssignmentStmt(lvalues=targets, rvalue=value):
                self.operands.update(chain.from_iterable(map(_unpacked, targets, repeat(value))))
            case ComparisonExpr(operators=operators, operands=[_, *rights]):
                self.operands.update((right, _typed(right)) for operator, right in zip(operators, rights) if operator in {"in", "not in"})
            case CallExpr(args=arguments, arg_kinds=kinds, arg_names=names, callee=callee) if any(map(_held, actuals := tuple(map(_typed, arguments)))):
                selected = next(
                    (
                        formals
                        for signature in _called(callee)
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
                self.operands.update(
                    (argument, actual)
                    for index, (argument, actual, kind) in enumerate(zip(arguments, actuals, kinds))
                    if kind is ArgKind.ARG_STAR or (index in selected and all(isinstance(member, Instance) and _iterating(member.type) for member in selected[index]))
                )
            case _:
                pass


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


def _called(callee: Expression, /) -> list[CallableType]:
    """Signatures a callee resolves to: a class's constructor, or a function refurb's `get_mypy_type` resolves, an overload set and a decorated function included."""
    match callee, get_mypy_type(callee):
        case _, TypeInfo() as info if isinstance(called := type_object_type(info), FunctionLike):
            return called.items
        case (_, Type() as found) | (RefExpr(node=OverloadedFuncDef(type=Type() as found) | Decorator(type=Type() as found)), _) if isinstance(called := get_proper_type(found), FunctionLike):
            return called.items
        case _:
            return []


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


# --- [COMPOSITION] ----------------------------------------------------------------------


def check(node: MypyFile, errors: list[Error]) -> None:
    """Reports each `Result` declaring a text or exception error type, and each operand iterated while it can hold `Nothing` or `Error`.

    A coroutine declares the result its awaitable returns, a type alias the type it names.
    """
    walk = _Walk()
    walk.accept(node)
    errors.extend((
        *(
            ErrorMisusedExpressionError.from_node(declaration, f"`{declaration.name}` declares `{untyped.name}` as `Result` error type, declare the package fault type")
            for _, symbol, _ in node.local_definitions()
            for definition in ((*symbol.node.items, symbol.node.impl) if isinstance(symbol.node, OverloadedFuncDef) else (symbol.node,))
            for declaration in (definition.func if isinstance(definition, Decorator) else definition,)
            if isinstance(declaration, TypeAlias | FuncDef)
            for untyped in _faults(declaration)
        ),
        *(
            ErrorMisusedExpressionError.from_node(operand, f"`{stringify(operand)}` can hold `{info.name}`, whose iteration raises `EffectError`, read the value through its members or a pattern")
            for operand, found in walk.operands.items()
            for info in _held(found)[:1]
        ),
    ))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorMisusedExpressionError", "check")
