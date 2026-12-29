"""Expression patterns written in Python, aligned with mypy's typed tree by node kind, value, and resolved declaration."""

import builtins
from collections.abc import Iterator, Mapping
from functools import cache
from itertools import chain
from keyword import iskeyword
import sys

from mypy.errors import Errors
from mypy.nodes import Expression, ExpressionStmt, MemberExpr, NameExpr, RefExpr
from mypy.options import Options
from mypy.parse import parse

from refurb_taraz.symbols import resolved
from refurb_taraz.traversal import fields, same

# --- [VALUES] ---------------------------------------------------------------------------

MATERIALIZED = ("list(source)", "tuple(source)", "[*source]", "(*source,)")

# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def pattern(form: str, /, version: tuple[int, int] = sys.version_info[:2]) -> Expression:
    """Parses a form with mypy at its target grammar version."""
    options = Options()
    options.python_version = version
    errors = Errors(options)
    match parse(form, "<form>", None, errors, options, eager=True).defs:
        case [ExpressionStmt(expr=expression)] if not errors.is_errors():
            return expression
        case _:
            raise ValueError(form)


def symbol(reference: Expression, /) -> str:
    """Fullname a pattern reference states: a builtin, or a dotted name under a standard library module, empty for a capture."""
    match reference:
        case NameExpr(name=name) if hasattr(builtins, name) or iskeyword(name):
            return f"builtins.{name}"
        case MemberExpr(expr=NameExpr(name=module), name=name) if module in sys.stdlib_module_names:
            return f"{module}.{name}"
        case MemberExpr(expr=owner, name=name) if head := symbol(owner):
            return f"{head}.{name}"
        case _:
            return ""


def matched(form: Expression, found: Expression, /) -> Mapping[str, Expression] | None:
    """Captures of a pattern over an expression, with repeated names meeting the same bindings."""
    pairs = tuple(_aligned(form, found))
    captures = dict(pair for pair in pairs if pair is not None)
    return captures if all(pair is not None and (pair[1] is captures[pair[0]] or same(pair[1], captures[pair[0]])) for pair in pairs) else None


def _aligned(form: object, found: object, /) -> Iterator[tuple[str, Expression] | None]:
    """Each capture or declaration with the expression it meets, and `None` where the trees differ."""
    match form, found:
        case RefExpr(), _ if name := symbol(form):
            return iter(((name, found) if isinstance(found, RefExpr) and resolved(found) == name else None,))
        case NameExpr(name=name), Expression():
            return iter(((name, found),))
        case MemberExpr(expr=owner, name=name), MemberExpr(expr=held, name=other) if name == other:
            return _aligned(owner, held)
        case Expression(), Expression() if type(form) is type(found) and not isinstance(form, RefExpr):
            return _aligned(fields(form), fields(found))
        case ((tuple() | list()), (tuple() | list())) if len(form) == len(found):
            return chain.from_iterable(map(_aligned, form, found))
        case _:
            return iter(() if form == found and not isinstance(form, Expression) else (None,))


def captured(expression: Expression, /, *forms: str) -> Expression | None:
    """The expression the one capture of the first matching form meets."""
    return next((part for form in forms for name, part in (matched(pattern(form), expression) or {}).items() if "." not in name), None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("MATERIALIZED", "captured", "matched", "pattern", "symbol")
