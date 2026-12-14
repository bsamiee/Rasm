"""Statements discarding the selection or iteration they build."""

import collections
from collections.abc import Iterable
from itertools import chain
from typing import override, Self

from mypy.nodes import (
    AssignmentStmt,
    CallExpr,
    ConditionalExpr,
    DictionaryComprehension,
    Expression,
    ExpressionStmt,
    GeneratorExpr,
    ListComprehension,
    ListExpr,
    NameExpr,
    OpExpr,
    RefExpr,
    SetComprehension,
    SetExpr,
    StarExpr,
    TupleExpr,
)

from .rules import File, Rule
from .symbols import fullname

# --- [CONSTANTS] ------------------------------------------------------------------------

_CONSUMERS = frozenset(map(fullname, (frozenset, list, set, tuple, collections.deque)))
_LAZY = frozenset((fullname(filter), "builtins.map"))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _iterating(value: Expression, /) -> bool:
    match value:
        case GeneratorExpr(is_async=asynchronous):
            return not any(asynchronous)
        case CallExpr(callee=RefExpr(fullname=name)):
            return name in _LAZY
        case _:
            return False


def _dropped(value: Expression, /) -> bool:
    """Whether a value is a conditional, a boolean operation, a comprehension, or a collection consuming an iteration."""
    match value:
        case ConditionalExpr() | OpExpr(op="and" | "or") | ListComprehension() | SetComprehension() | DictionaryComprehension():
            return True
        case CallExpr(callee=RefExpr(fullname=name), args=[first, *rest], arg_names=[None, *keywords], arg_kinds=[kind, *_]):
            return name in _CONSUMERS and len(rest) <= 1 and None not in keywords and kind.is_positional() and _iterating(first)
        case ListExpr(items=[StarExpr(expr=part)]) | SetExpr(items=[StarExpr(expr=part)]) | TupleExpr(items=[StarExpr(expr=part)]):
            return _iterating(part)
        case _:
            return False


# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorDiscardedIteration(Rule):
    """Statement building a selection or iteration for its effects alone, whose results and failures the caller never receives.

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
    def found(cls, file: File, /) -> Iterable[Self]:
        """Reports each expression statement, or assignment to `_`, whose value is built to be dropped."""
        discarded = chain(
            ((found, found.expr) for found in file.nodes(ExpressionStmt)),
            ((found, found.rvalue) for found in file.nodes(AssignmentStmt) for target in found.lvalues if len(found.lvalues) == 1 and isinstance(target, NameExpr) and target.name == "_"),
        )
        return (
            cls.at(
                found,
                f"`{file.line(found)}` builds a selection or iteration and discards it, return or bind the value it builds, or run the per-item effect inside the expression whose result the caller receives (`catch(...)(tuple)`, `anyio` gather)",
            )
            for found, value in discarded
            if _dropped(value)
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorDiscardedIteration",)
