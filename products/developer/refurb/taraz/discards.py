"""Statements discarding the selection, iteration, `Option`, or `Result` they build."""

from collections.abc import Iterable, Iterator
from itertools import chain
from typing import override, Self

import expression
from mypy.nodes import AssignmentStmt, ConditionalExpr, DictionaryComprehension, ExpressionStmt, GeneratorExpr, ListComprehension, NameExpr, OpExpr, SetComprehension, WithStmt
from mypy.types import flatten_nested_unions, get_proper_type, Instance, Type

from refurb_taraz.modules import Module
from refurb_taraz.patterns import captured, MATERIALIZED
from refurb_taraz.rules import Rule
from refurb_taraz.symbols import classed, fullname, typed

# --- [VALUES] ---------------------------------------------------------------------------

_CONSUMED = (*MATERIALIZED, "set(source)", "{*source}", "frozenset(source)", "collections.deque(source)", "collections.deque(source, maxlen=size)")
_OUTCOMES = frozenset(map(fullname, (expression.Some, expression.Nothing, expression.Ok, expression.Error)))
_ABSENT = fullname(expression.Nothing)

# --- [ENTRY_POINTS] ---------------------------------------------------------------------


class ErrorDiscardedIteration(Rule):
    """Statement building a selection, an iteration, an `Option`, or a `Result` for its effects alone, whose results and failures the caller never receives.

    An `Option` or `Result` statement (`Some(item).filter(measured).map(effect)`) drops the failure or absence it holds, and one typed `Nothing` alone holds neither.
    Statements of a `with pytest.raises(...)` block build nothing, as the call they make raises.

    Bad:

    ```
    [send(row) for row in rows]
    ```

    Good:

    ```
    return tuple(send(row) for row in rows)
    ```
    """

    code = 125
    categories = ("readability",)

    @override
    @classmethod
    def found(cls, file: Module, /) -> Iterable[Self]:
        """Reports each expression statement, or assignment to `_`, whose value is built to be dropped, an iteration's or selection's apart from an outcome's."""
        raising = frozenset(call for _, call in file.calls(("_pytest.raises.raises",)))
        raised = frozenset(statement for block in file.nodes(WithStmt) if not raising.isdisjoint(block.expr) for statement in block.body.body)
        discarded = chain(
            ((found, found.expr) for found in file.nodes(ExpressionStmt) if found not in raised),
            ((found, found.rvalue) for found in file.nodes(AssignmentStmt) for target in found.lvalues if len(found.lvalues) == 1 and isinstance(target, NameExpr) and target.name == "_"),
        )
        return (
            cls.at(
                found,
                f"`{file.line(found)}` builds an `Option` or `Result` and discards it, return or bind it, or match its cases where the caller handles each"
                if held
                else f"`{file.line(found)}` builds a selection or iteration and discards it, return or bind the value it builds, or run the per-item effect inside the expression whose result the caller receives (`catch(...)(tuple)`, `anyio` gather)",
            )
            for found, value in discarded
            for source in (captured(value, *_CONSUMED),)
            for kind in (typed(value),)
            for kinds in (
                frozenset(
                    outcome
                    for member in (map(get_proper_type, flatten_nested_unions([kind])) if isinstance(kind, Type) else ())
                    if isinstance(member, Instance)
                    for outcome in _OUTCOMES
                    if member.type.has_base(outcome)
                ),
            )
            for held in (bool(kinds - {_ABSENT}),)
            if held
            or isinstance(value, ConditionalExpr | ListComprehension | SetComprehension | DictionaryComprehension)
            or (isinstance(value, OpExpr) and value.op in {"and", "or"})
            or (isinstance(source, GeneratorExpr) and not any(source.is_async))
            or (source is not None and (iterated := classed(source)) is not None and iterated.get(Iterator.__next__.__name__) is not None)
        )
