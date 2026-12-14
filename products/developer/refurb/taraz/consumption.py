"""How expressions consume a collection: whole copies, first-item reads, and comparisons of a count against emptiness."""

from collections.abc import Collection, Iterator, Mapping
from itertools import chain
from types import MappingProxyType

from mypy.nodes import ArgKind, CallExpr, ComparisonExpr, Expression, IndexExpr, IntExpr, ListExpr, MemberExpr, RefExpr, StarExpr, TupleExpr

from .rules import File

# --- [CONSTANTS] ------------------------------------------------------------------------

_POPULATED: Mapping[tuple[str, int], bool] = MappingProxyType({(">", 0): True, ("!=", 0): True, (">=", 1): True, ("==", 0): False, ("<=", 0): False, ("<", 1): False})
_REVERSED: Mapping[str, str] = MappingProxyType({">": "<", "<": ">", ">=": "<=", "<=": ">="})

# --- [OPERATIONS] -----------------------------------------------------------------------


def argument(expression: Expression, names: Collection[str], /) -> Expression | None:
    """The single positional argument of a call to one of the named declarations."""
    match expression:
        case CallExpr(callee=RefExpr(fullname=name), args=[part], arg_kinds=[ArgKind.ARG_POS]) if name in names:
            return part
        case _:
            return None


def copied(expression: Expression, /) -> Expression | None:
    """The source a whole copy reads: `list` or `tuple` of it, or a display spreading it alone."""
    match expression:
        case ListExpr(items=[StarExpr(expr=part)]) | TupleExpr(items=[StarExpr(expr=part)]):
            return part
        case _:
            return argument(expression, ("builtins.list", "builtins.tuple"))


def firsts(file: File, /) -> Iterator[tuple[Expression, Expression]]:
    """Each read of a collection's first item, with the collection: `next` of it or of its iterator, index `0`, and `pop(0)`."""
    return chain(
        ((call, argument(call.args[0], ("builtins.iter",)) or call.args[0]) for _, call in file.calls(("builtins.next",)) if call.args),
        ((found, found.base) for found in file.nodes(IndexExpr) if isinstance(found.index, IntExpr) and found.index.value == 0),
        ((call, call.callee.expr) for call in file.named("pop") if isinstance(call.callee, MemberExpr) and len(call.args) == 1 and isinstance(index := call.args[0], IntExpr) and index.value == 0),
    )


def population(comparison: ComparisonExpr, /) -> tuple[Expression, bool] | None:
    """The count a comparison against zero or one tests, and whether the comparison holds for a populated collection."""
    match comparison:
        case ComparisonExpr(operators=[operator], operands=[count, IntExpr(value=bound)]) if (operator, bound) in _POPULATED:
            return count, _POPULATED[operator, bound]
        case ComparisonExpr(operators=[operator], operands=[IntExpr(value=bound), count]) if (_REVERSED.get(operator, operator), bound) in _POPULATED:
            return count, _POPULATED[_REVERSED.get(operator, operator), bound]
        case _:
            return None


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("argument", "copied", "firsts", "population")
