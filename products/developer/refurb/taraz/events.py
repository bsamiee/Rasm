"""Structlog log fields lost to event text, positional arguments, or a discarded logger."""

from collections.abc import Collection
from functools import reduce
from inspect import getmembers, isfunction, signature
from itertools import accumulate, chain
from operator import and_
from types import MappingProxyType
from typing import get_protocol_members

from expression import NOTHING, Some
from expression.collections import Seq
from mypy.nodes import ArgKind, CallExpr, Expression, ExpressionStmt, FUNC_NO_INFO, FuncDef, get_func_def, ListExpr, MemberExpr, OpExpr, RefExpr, StarExpr, StrExpr, TupleExpr, Var
from mypy.types import CallableType, find_unpack_in_list, get_proper_type, TupleType, Type, TypeVarTupleType, UnpackType
from refurb.checks.common import get_mypy_type, is_subclass
from refurb.error import Error
import structlog
from structlog.stdlib import AsyncBoundLogger
from structlog.typing import BindableLogger, FilteringBoundLogger

from .findings import Finding, fullname

# --- [CONSTANTS] ------------------------------------------------------------------------

_LOGGERS = frozenset(map(fullname, (FilteringBoundLogger, BindableLogger, structlog.BoundLoggerBase, AsyncBoundLogger)))
_FACTORIES = frozenset(map(fullname, (structlog.get_logger, structlog.stdlib.get_logger, structlog.wrap_logger)))
_BINDERS = frozenset(name for name in get_protocol_members(BindableLogger) if not name.startswith("_"))
_EVENTS = MappingProxyType({
    name: index for name, member in getmembers(FilteringBoundLogger, isfunction) for index, parameter in enumerate(signature(member).parameters, start=-1) if parameter == "event"
})

# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorLostLogField(Finding):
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


# --- [OPERATIONS] -----------------------------------------------------------------------


def _typed(expression: Expression, *owners: str) -> bool:
    return isinstance(found := get_mypy_type(expression), Type) and is_subclass(get_proper_type(found), *owners)


# --- [COMPOSITION] ----------------------------------------------------------------------


def check(node: CallExpr | ExpressionStmt, errors: list[Error]) -> None:
    """Reports each structlog call that loses a log field."""

    def logger(expression: Expression) -> bool:
        root = reduce(
            lambda _, bound: bound,
            Seq.unfold(
                lambda bound: Some((bound.callee.expr, bound.callee.expr)) if isinstance(bound, CallExpr) and isinstance(bound.callee, MemberExpr) and bound.callee.name in _BINDERS else NOTHING,
                expression,
            ),
            expression,
        )
        match root:
            case CallExpr(callee=RefExpr(fullname=name)) if name in _FACTORIES:
                return True
            case CallExpr(callee=RefExpr(node=Var(type=CallableType() as signature, is_final=True))) if (factory := get_func_def(signature)) is not None and factory.fullname in _FACTORIES:
                return True
            case _:
                return _typed(root, *_LOGGERS)

    def resolved(callee: Expression, names: Collection[str]) -> str | None:
        match callee:
            case MemberExpr(name=method, expr=receiver) if method in names and logger(receiver):
                return method
            case RefExpr(node=Var(type=CallableType(is_bound=True) as signature, is_final=True)) if (
                isinstance(function := get_func_def(signature), FuncDef) and function.info is not FUNC_NO_INFO and any(base.fullname in _LOGGERS for base in function.info.mro)
            ):
                return function.name
            case _:
                return None

    def spread(argument: Expression, kind: ArgKind) -> tuple[tuple[Expression, int, bool], ...]:
        """Positional slots an argument fills: each item of a literal spread, the length of a typed tuple spread, exact while no variadic part or untyped spread precedes it."""
        found = get_mypy_type(argument) if kind is ArgKind.ARG_STAR and not isinstance(argument, TupleExpr | ListExpr) else None
        match argument, kind, get_proper_type(found) if isinstance(found, Type) else None:
            case TupleExpr(items=items) | ListExpr(items=items), ArgKind.ARG_STAR, _:
                return tuple(chain.from_iterable(spread(item.expr, ArgKind.ARG_STAR) if isinstance(item, StarExpr) else spread(item, ArgKind.ARG_POS) for item in items))
            case _, ArgKind.ARG_STAR, TupleType() as proper:
                return (
                    (
                        argument,
                        proper.length() - sum(1 - (item.type.min_len if isinstance(item.type, TypeVarTupleType) else 0) for item in proper.items if isinstance(item, UnpackType)),
                        find_unpack_in_list(proper.items) is None,
                    ),
                )
            case _, ArgKind.ARG_STAR, _:
                return ((argument, 0, False),)
            case _, ArgKind.ARG_POS, _:
                return ((argument, 1, True),)
            case _:
                return ()

    def formatted(event: Expression) -> bool:
        match event:
            case OpExpr(op="%" | "+", left=StrExpr(), right=StrExpr()):
                return False
            case OpExpr(op="%" | "+") | CallExpr(callee=RefExpr(fullname="builtins.str" | "builtins.repr" | "builtins.format")):
                return True
            case CallExpr(callee=MemberExpr(name="format" | "join", expr=receiver)):
                return _typed(receiver, fullname(str))
            case _:
                return False

    match node:
        case ExpressionStmt(expr=CallExpr(callee=callee)) if (method := resolved(callee, _BINDERS)) in _BINDERS:
            errors.append(ErrorLostLogField.from_node(node, f"Statement discards the bound logger `{method}` returns, assign it and log through it"))
        case CallExpr(callee=callee) if (method := resolved(callee, _EVENTS)) is not None and (position := _EVENTS.get(method)) is not None:
            slots = tuple(chain.from_iterable(map(spread, node.args, node.arg_kinds)))
            event = next(
                (
                    argument
                    for (argument, count, _), start, exact in zip(slots, accumulate((count for _, count, _ in slots), initial=0), accumulate((exact for _, _, exact in slots), and_))
                    if exact and start <= position < start + count
                ),
                next((argument for argument, kind, name in zip(node.args, node.arg_kinds, node.arg_names) if kind is ArgKind.ARG_NAMED and name == "event"), None),
            )
            errors.extend((
                *((ErrorLostLogField.from_node(event, f"`{method}` formats values into event text, pass each value as a keyword argument"),) if event is not None and formatted(event) else ()),
                *(
                    (ErrorLostLogField.from_node(callee, f"`{method}` takes positional event arguments, pass each value as a keyword argument"),)
                    if sum(count for _, count, _ in slots) > position + 1
                    else ()
                ),
            ))
        case _:
            pass


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorLostLogField", "check")
