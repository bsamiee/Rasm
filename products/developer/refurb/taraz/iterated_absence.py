"""Values iterated while they can hold `Nothing` or `Error`."""

from collections.abc import Iterable
from itertools import chain, repeat
from typing import override, Self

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
    GeneratorExpr,
    ListExpr,
    OverloadedFuncDef,
    RefExpr,
    StarExpr,
    TupleExpr,
    TypeInfo,
    YieldFromExpr,
)
from mypy.subtypes import is_subtype
from mypy.typeops import type_object_type
from mypy.types import AnyType, flatten_nested_unions, FunctionLike, get_proper_type, Instance, is_named_instance, TupleType, Type, TypeOfAny
from refurb.checks.common import stringify

from .rules import File, Rule
from .symbols import fullname, typed

# --- [CONSTANTS] ------------------------------------------------------------------------

_EMPTY = tuple(map(fullname, (expression.Nothing, expression.Error)))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _typed(expression: Expression, /) -> Type:
    """Type of an expression, `Any` where it names a symbol or resolves to nothing."""
    return found if isinstance(found := typed(expression), Type) else AnyType(TypeOfAny.special_form)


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
    """Operands an assignment target unpacks, at each depth of its pattern."""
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


def _passed(call: CallExpr, /) -> tuple[tuple[Expression, Type], ...]:
    """Arguments a call's matched signature takes as an iterable, the signature a class's constructor or the function, overload set, or decorated function its callee resolves to."""
    actuals = tuple(map(_typed, call.args))
    callee, declared = typed(call.callee), call.callee.node if isinstance(call.callee, RefExpr) else None
    signatures = (
        made.items
        for made in (
            type_object_type(callee) if isinstance(callee, TypeInfo) else callee,
            get_proper_type(declared.type) if isinstance(declared, OverloadedFuncDef | Decorator) and declared.type else None,
        )
        if isinstance(made, FunctionLike)
    )

    def formals(signature: FunctionLike) -> dict[int, tuple[Type, ...]]:
        """Members of each argument's declared type that accept it, none where the signature does not take the call."""
        mapped = map_actuals_to_formals(call.arg_kinds, call.arg_names, signature.arg_kinds, signature.arg_names, actuals.__getitem__)
        fits = sorted(chain.from_iterable(mapped)) == list(range(len(actuals))) and all(indices or not kind.is_required() for indices, kind in zip(mapped, signature.arg_kinds))
        accepted = {
            index: tuple(member for member in map(get_proper_type, flatten_nested_unions([erase_typevars(formal)])) if is_subtype(actuals[index], member))
            for indices, formal in zip(mapped, signature.arg_types)
            for index in indices
        }
        return accepted if fits and all(accepted.values()) else {}

    selected = next(filter(None, map(formals, next(signatures, ()))), {}) if any(map(_held, actuals)) else {}
    return tuple(
        (argument, actual)
        for index, (argument, actual, kind) in enumerate(zip(call.args, actuals, call.arg_kinds))
        if kind is ArgKind.ARG_STAR or (index in selected and all(isinstance(member, Instance) and _iterating(member.type) for member in selected[index]))
    )


def _looped(target: Expression, sequence: Expression, /) -> tuple[tuple[Expression, Type], ...]:
    return ((sequence, found := _typed(sequence)), *_unpacked(target, _element(found)))


# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorIteratedAbsence(Rule):
    """Value iterated while it can hold `Nothing` or `Error`, which raises `EffectError` in place of yielding nothing.

    Bad:

    ```
    keywords = dict(zip(("icon_value",), value))
    ```

    Good:

    ```
    keywords = dict(zip(("icon_value",), value.to_list()))
    ```
    """

    code = 117
    categories = ("expression",)

    @override
    @classmethod
    def found(cls, file: File, /) -> Iterable[Self]:
        """Reports each operand a loop, unpacking, delegation, membership test, or iterable parameter reads."""
        operands = chain(
            ((found.expr, _typed(found.expr)) for found in file.nodes(StarExpr, YieldFromExpr)),
            chain.from_iterable(_looped(found.index, found.expr) for found in file.nodes(ForStmt) if not found.is_async),
            chain.from_iterable(
                _looped(target, sequence)
                for found in file.nodes(GeneratorExpr, DictionaryComprehension)
                for target, sequence, waited in zip(found.indices, found.sequences, found.is_async)
                if not waited
            ),
            chain.from_iterable(_unpacked(target, found.rvalue) for found in file.nodes(AssignmentStmt) for target in found.lvalues),
            ((right, _typed(right)) for found in file.nodes(ComparisonExpr) for operator, right in zip(found.operators, found.operands[1:]) if operator in {"in", "not in"}),
            chain.from_iterable(map(_passed, file.nodes(CallExpr))),
        )
        return (
            cls.at(operand, f"`{stringify(operand)}` can hold `{info.name}`, whose iteration raises `EffectError`, read the value through its members or a pattern")
            for operand, found in dict(operands).items()
            for info in _held(found)[:1]
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorIteratedAbsence",)
