"""Statements discarding the selection or iteration they build."""

from collections.abc import Iterable
from itertools import chain
from typing import override, Self

from mypy.nodes import AssignmentStmt, CallExpr, ConditionalExpr, DictionaryComprehension, ExpressionStmt, GeneratorExpr, ListComprehension, NameExpr, OpExpr, SetComprehension

from .consumption import COPIES
from .patterns import captured
from .rules import File, Rule
from .symbols import fullname, resolved

# --- [CONSTANTS] ------------------------------------------------------------------------

_CONSUMED = (*COPIES, "set(source)", "{*source}", "frozenset(source)", "collections.deque(source)", "collections.deque(source, maxlen=size)")
_LAZY = frozenset((fullname(filter), "builtins.map"))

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
            for source in (captured(value, *_CONSUMED),)
            if isinstance(value, ConditionalExpr | ListComprehension | SetComprehension | DictionaryComprehension)
            or (isinstance(value, OpExpr) and value.op in {"and", "or"})
            or (isinstance(source, GeneratorExpr) and not any(source.is_async))
            or (isinstance(source, CallExpr) and resolved(source.callee) in _LAZY)
        )
