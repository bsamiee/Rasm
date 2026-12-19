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

from .symbols import resolved
from .traversal import fields, same

# --- [CONSTANTS] ------------------------------------------------------------------------

MATERIALIZED = ("list(source)", "tuple(source)", "[*source]", "(*source,)")

# --- [OPERATIONS] -----------------------------------------------------------------------


@cache
def pattern(form: str, /) -> Expression:
    """Parses a form with mypy's own parser."""
    options = Options()
    match parse(form, "<form>", None, Errors(options), options, eager=True).defs:
        case [ExpressionStmt(expr=expression)]:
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


def _aligned(form: object, found: object, /) -> Iterator[tuple[str, Expression] | None]:
    """Each capture and declaration with the expression it meets, and `None` where the trees differ."""
    match form, found:
        case RefExpr(), RefExpr() if name := symbol(form):
            return iter(((name, found) if resolved(found) == name else None,))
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


def matched(form: Expression, found: Expression, /) -> Mapping[str, Expression] | None:
    """Captures and declarations of a pattern over an expression, a name it repeats meeting one operation over the same bindings."""
    match tuple(iter(chain(_aligned(form, found), (("", form),)).__next__, None)):
        case [*pairs, ("", _)]:
            captures = dict(pairs)
            return captures if all(part is (held := captures[name]) or same(part, held) for name, part in pairs) else None
        case _:
            return None


def captured(expression: Expression, /, *forms: str) -> Expression | None:
    """The expression the one capture of the first matching form meets."""
    return next((part for form in forms for name, part in (matched(pattern(form), expression) or {}).items() if "." not in name), None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("MATERIALIZED", "captured", "matched", "pattern", "symbol")
