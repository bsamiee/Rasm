"""Values iterated while they can hold `Nothing` or `Error`."""

from collections.abc import Iterable
from itertools import chain, repeat
from typing import override, Self

from mypy.maptype import map_instance_to_supertype
from mypy.meet import is_overlapping_types
from mypy.nodes import (
    ArgKind,
    AssignmentStmt,
    CallExpr,
    ComparisonExpr,
    DictionaryComprehension,
    Expression,
    ForStmt,
    GeneratorExpr,
    IfStmt,
    ListExpr,
    NameExpr,
    RefExpr,
    StarExpr,
    TupleExpr,
    TypeInfo,
    Var,
    YieldFromExpr,
)
from mypy.subtypes import is_subtype
from mypy.types import AnyType, flatten_nested_unions, get_proper_type, Instance, is_named_instance, TupleType, Type, TypeOfAny
from mypy.typevars import fill_typevars_with_any
from refurb.checks.common import stringify

from refurb_taraz.modules import Module
from refurb_taraz.rules import Rule
from refurb_taraz.symbols import EMPTY, formals, value_type
from refurb_taraz.traversal import in_frame, walked

# --- [OPERATIONS] -----------------------------------------------------------------------


def _held(found: Type, narrowed: Type | None = None, /) -> TypeInfo | None:
    members = map(get_proper_type, flatten_nested_unions([found]))
    return next((item.type for item in members if is_named_instance(item, EMPTY) and (narrowed is None or is_overlapping_types(item, narrowed))), None)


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
    operand, found = (source, value_type(source)) if isinstance(source, Expression) else (target, source)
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
    """Arguments a call's matched signature takes as an iterable."""
    actuals = tuple(map(value_type, call.args))
    selected = formals(call, actuals=actuals) if any(map(_held, actuals)) else {}
    return tuple(
        (argument, actual)
        for index, (argument, actual, kind) in enumerate(zip(call.args, actuals, call.arg_kinds))
        if kind is ArgKind.ARG_STAR or (index in selected and all(isinstance(member, Instance) and _iterating(member.type) for member in selected[index] if is_subtype(actual, member)))
    )


def _looped(target: Expression, sequence: Expression, /) -> tuple[tuple[Expression, Type], ...]:
    return ((sequence, found := value_type(sequence)), *_unpacked(target, _element(found)))


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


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
    def found(cls, file: Module, /) -> Iterable[Self]:
        """Reports each operand a loop, unpacking, delegation, membership test, or iterable parameter reads."""
        branches = {test: body for statement in file.nodes(IfStmt) for test, body in zip(statement.expr, statement.body, strict=True)}
        narrowed: dict[Expression, Type] = {
            read: restriction
            for test, captures in file.matches("isinstance(value, kind)")
            if test in branches and isinstance(value := captures["value"], NameExpr) and isinstance(symbol := value.node, Var)
            if isinstance(kind := captures["kind"], RefExpr) and isinstance(kind.node, TypeInfo) and _held(value_type(value)) is not None
            if not file.written[symbol] or ((initial := file.assigned_once.get(symbol)) is not None and initial.line < test.line)
            for restriction in (fill_typevars_with_any(kind.node),)
            for read in walked(branches[test], NameExpr, children=in_frame)
            if read.node is symbol
        }
        operands = chain(
            ((found.expr, value_type(found.expr)) for found in file.nodes(StarExpr, YieldFromExpr)),
            chain.from_iterable(_looped(found.index, found.expr) for found in file.nodes(ForStmt) if not found.is_async),
            chain.from_iterable(
                _looped(target, sequence)
                for found in file.nodes(GeneratorExpr, DictionaryComprehension)
                for target, sequence, waited in zip(found.indices, found.sequences, found.is_async)
                if not waited
            ),
            chain.from_iterable(_unpacked(target, found.rvalue) for found in file.nodes(AssignmentStmt) for target in found.lvalues),
            ((right, value_type(right)) for found in file.nodes(ComparisonExpr) for operator, right in zip(found.operators, found.operands[1:]) if operator in {"in", "not in"}),
            chain.from_iterable(map(_passed, file.nodes(CallExpr))),
        )
        return (
            cls.at(operand, f"`{stringify(operand)}` can hold `{info.name}`, whose iteration raises `EffectError`, read the value through its members or a pattern")
            for operand, found in dict(operands).items()
            if operand not in file.raised and (info := _held(found, narrowed.get(operand))) is not None
        )
