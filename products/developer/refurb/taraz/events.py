"""Structlog log fields lost to event text, positional arguments, or a discarded logger."""

from collections.abc import Collection, Iterable
from inspect import getmembers, isfunction, signature
from itertools import accumulate, chain
from operator import and_
from types import MappingProxyType
from typing import get_protocol_members, override, Self

from mypy.nodes import ArgKind, CallExpr, Expression, ExpressionStmt, FUNC_NO_INFO, FuncDef, get_func_def, ListExpr, MemberExpr, OpExpr, RefExpr, StarExpr, StrExpr, TupleExpr, Var
from mypy.types import CallableType, find_unpack_in_list, TupleType, TypeVarTupleType, UnpackType
from refurb.checks.common import is_subclass
import structlog
from structlog.stdlib import AsyncBoundLogger
from structlog.typing import BindableLogger, FilteringBoundLogger

from .rules import File, Rule
from .symbols import fullname, typed
from .traversal import descended

# --- [CONSTANTS] ------------------------------------------------------------------------

_LOGGERS = frozenset(map(fullname, (FilteringBoundLogger, BindableLogger, structlog.BoundLoggerBase, AsyncBoundLogger)))
_FACTORIES = frozenset(map(fullname, (structlog.get_logger, structlog.stdlib.get_logger, structlog.wrap_logger)))
_BINDERS = frozenset(name for name in get_protocol_members(BindableLogger) if not name.startswith("_"))
_EVENTS = MappingProxyType({
    name: index for name, member in getmembers(FilteringBoundLogger, isfunction) for index, parameter in enumerate(signature(member).parameters, start=-1) if parameter == "event"
})

# --- [OPERATIONS] -----------------------------------------------------------------------


def _logger(expression: Expression, /) -> bool:
    """Whether an expression is a logger, through every binding chained on it."""
    *_, root = descended((expression,), lambda bound: (bound.callee.expr,) if isinstance(bound, CallExpr) and isinstance(bound.callee, MemberExpr) and bound.callee.name in _BINDERS else ())
    match root:
        case CallExpr(callee=RefExpr(fullname=name)) if name in _FACTORIES:
            return True
        case CallExpr(callee=RefExpr(node=Var(type=CallableType() as signature, is_final=True))) if (factory := get_func_def(signature)) is not None and factory.fullname in _FACTORIES:
            return True
        case _:
            return is_subclass(typed(root), *_LOGGERS)


def _method(callee: Expression, names: Collection[str], /) -> str | None:
    """The logger method of the given names a callee reaches, directly or through a final alias."""
    match callee:
        case MemberExpr(name=method, expr=receiver) if method in names and _logger(receiver):
            return method
        case RefExpr(node=Var(type=CallableType(is_bound=True) as signature, is_final=True)) if (
            isinstance(function := get_func_def(signature), FuncDef)
            and function.name in names
            and function.info is not FUNC_NO_INFO
            and any(base.fullname in _LOGGERS for base in function.info.mro)
        ):
            return function.name
        case _:
            return None


def _slots(argument: Expression, kind: ArgKind, /) -> tuple[tuple[Expression, int, bool], ...]:
    """Positional slots an argument fills: each item of a literal spread, the length of a typed tuple spread, exact while no variadic part or untyped spread precedes it."""
    match argument, kind, None if isinstance(argument, TupleExpr | ListExpr) else typed(argument):
        case _, ArgKind.ARG_POS, _:
            return ((argument, 1, True),)
        case TupleExpr(items=items) | ListExpr(items=items), ArgKind.ARG_STAR, _:
            return tuple(chain.from_iterable(_slots(item.expr, ArgKind.ARG_STAR) if isinstance(item, StarExpr) else _slots(item, ArgKind.ARG_POS) for item in items))
        case _, ArgKind.ARG_STAR, TupleType() as spread:
            variadic = sum(1 - (item.type.min_len if isinstance(item.type, TypeVarTupleType) else 0) for item in spread.items if isinstance(item, UnpackType))
            return ((argument, spread.length() - variadic, find_unpack_in_list(spread.items) is None),)
        case _, ArgKind.ARG_STAR, _:
            return ((argument, 0, False),)
        case _:
            return ()


def _formatted(event: Expression, /) -> bool:
    match event:
        case OpExpr(op="%" | "+", left=StrExpr(), right=StrExpr()):
            return False
        case OpExpr(op="%" | "+") | CallExpr(callee=RefExpr(fullname="builtins.str" | "builtins.repr" | "builtins.format")):
            return True
        case CallExpr(callee=MemberExpr(name="format" | "join", expr=receiver)):
            return is_subclass(typed(receiver), fullname(str))
        case _:
            return False


# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorLostLogField(Rule):
    """Structlog value in event text, a positional argument, or a discarded bound logger in place of a keyword field.

    Bad:

    ```
    logger.info(f"Queue sent {issued}")
    logger.info("Queue sent %s", issued)
    logger.bind(issued=issued)
    ```

    Good:

    ```
    logger.info("Queue sent", issued=issued)
    logger.bind(issued=issued).info("Queue sent")
    ```
    """

    code = 103
    categories = ("logging",)

    @override
    @classmethod
    def found(cls, file: File, /) -> Iterable[Self]:
        """Reports each structlog call that loses a log field."""

        def lost(call: CallExpr, method: str) -> Iterable[Self]:
            position = _EVENTS[method]
            slots = tuple(chain.from_iterable(map(_slots, call.args, call.arg_kinds)))
            starts = accumulate((count for _, count, _ in slots), initial=0)
            exact = accumulate((settled for _, _, settled in slots), and_)
            named = (argument for argument, kind, name in zip(call.args, call.arg_kinds, call.arg_names) if kind is ArgKind.ARG_NAMED and name == "event")
            event = next((argument for (argument, count, _), start, settled in zip(slots, starts, exact) if settled and start <= position < start + count), next(named, None))
            return (
                *((cls.at(event, f"`{method}` formats values into event text, pass each value as a keyword argument"),) if event is not None and _formatted(event) else ()),
                *((cls.at(call.callee, f"`{method}` takes positional event arguments, pass each value as a keyword argument"),) if sum(count for _, count, _ in slots) > position + 1 else ()),
            )

        return (
            *(
                cls.at(statement, f"Statement discards the bound logger `{method}` returns, assign it and log through it")
                for statement in file.nodes(ExpressionStmt)
                if isinstance(statement.expr, CallExpr) and (method := _method(statement.expr.callee, _BINDERS)) is not None
            ),
            *chain.from_iterable(lost(call, method) for call in file.nodes(CallExpr) if (method := _method(call.callee, _EVENTS)) is not None),
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorLostLogField",)
