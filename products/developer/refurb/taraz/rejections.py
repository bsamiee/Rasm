"""Handlers swallowing the error a member write raises."""

from collections.abc import Iterable
from typing import override, Self

from mypy.nodes import (
    AssignmentStmt,
    Block,
    BreakStmt,
    BytesExpr,
    CallExpr,
    ContinueStmt,
    Expression,
    ExpressionStmt,
    FloatExpr,
    IndexExpr,
    IntExpr,
    ListExpr,
    MemberExpr,
    NameExpr,
    PassStmt,
    RaiseStmt,
    RefExpr,
    ReturnStmt,
    Statement,
    StrExpr,
    TryStmt,
    TupleExpr,
    UnaryExpr,
)

from .rules import File, Rule
from .symbols import fullname
from .traversal import walked

# --- [CONSTANTS] ------------------------------------------------------------------------

_REJECTIONS = frozenset(map(fullname, (TypeError, ValueError, AttributeError, KeyError, IndexError, LookupError, OverflowError, RuntimeError)))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _stated(value: Expression | None, /) -> bool:
    """Whether a value is absent, a name, a literal, a plain string, or an attribute chain, negation, tuple, or list of them holding no call, subscript, operation, or await."""
    match value:
        case None | NameExpr() | IntExpr() | FloatExpr() | StrExpr() | BytesExpr():
            return True
        case MemberExpr(expr=part) | UnaryExpr(expr=part):
            return _stated(part)
        case TupleExpr(items=items) | ListExpr(items=items):
            return all(map(_stated, items))
        case _:
            return False


def _writing(statement: Statement, /) -> bool:
    """Whether a statement writes a stated value to a member or item of a held path, directly or through `setattr`."""
    match statement:
        case AssignmentStmt(lvalues=[MemberExpr(expr=NameExpr() | MemberExpr() as held)], rvalue=value):
            return _stated(held) and _stated(value)
        case AssignmentStmt(lvalues=[IndexExpr(base=NameExpr() | MemberExpr() as held, index=index)], rvalue=value):
            return _stated(held) and _stated(index) and _stated(value)
        case ExpressionStmt(expr=CallExpr(callee=RefExpr(fullname="builtins.setattr"), args=[_, _, value])):
            return _stated(value)
        case _:
            return False


def _leaving(statement: Statement, /) -> bool:
    return isinstance(statement, BreakStmt | ContinueStmt | PassStmt) or (isinstance(statement, ReturnStmt) and _stated(statement.expr))


def _swallowing(kind: Expression | None, name: NameExpr | None, handler: Block, /) -> bool:
    """Whether a handler of a rejection does other work than passing, and neither raises nor reads the error."""
    return (
        kind is not None
        and any(isinstance(part, RefExpr) and part.fullname in _REJECTIONS for part in (kind.items if isinstance(kind, TupleExpr) else (kind,)))
        and not (len(handler.body) == 1 and isinstance(handler.body[0], PassStmt | ContinueStmt))
        and not walked(handler, RaiseStmt)
        and not (name is not None and any(read.node is name.node for read in walked(handler, NameExpr)))
    )


# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorSwallowedRejection(Rule):
    """`try` of member writes alone whose handler drops the error a rejected value raises.

    Bad:

    ```
    try:
        record.width = width
    except ValueError:
        log.warning("rejected")
    ```

    Good:

    ```
    Record.parsed(width).map_error(partial(Fault.of, Reason.INVALID, width))
    ```
    """

    code = 114
    categories = ("readability",)

    @override
    @classmethod
    def found(cls, file: File, /) -> Iterable[Self]:
        """Reports each `try` whose body writes stated values and leaves, and whose rejection handler hides the error."""
        return (
            cls.at(
                found,
                f"`try` around `{file.line(written)}` discards the error a rejected value raises, validate values at construction or return the caught error as a typed failure holding it as cause",
            )
            for found in file.nodes(TryStmt)
            if all(_writing(statement) or _leaving(statement) for statement in found.body.body) and any(map(_swallowing, found.types, found.vars, found.handlers))
            for written in tuple(filter(_writing, found.body.body))[:1]
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorSwallowedRejection",)
