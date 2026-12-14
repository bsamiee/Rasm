"""Filesystem listings read for one entry, whose order the filesystem decides."""

from collections.abc import Iterable
from glob import glob, iglob
from itertools import chain
import pathlib
from pathlib import Path
from typing import override, Self

from mypy.nodes import (
    AssignmentStmt,
    BreakStmt,
    BytesExpr,
    CallExpr,
    Context,
    Expression,
    ForStmt,
    GeneratorExpr,
    IndexExpr,
    IntExpr,
    ListComprehension,
    ListExpr,
    MemberExpr,
    ReturnStmt,
    StarExpr,
    StrExpr,
    TupleExpr,
    UnaryExpr,
)
from refurb.checks.common import is_true_literal

from .consumption import copied, firsts
from .rules import File, Rule
from .symbols import fullname, resolved

# --- [CONSTANTS] ------------------------------------------------------------------------

_PATH_GLOB = f"{pathlib.__name__}.{Path.glob.__qualname__}"
_PATTERNS = frozenset((_PATH_GLOB, fullname(glob), fullname(iglob)))
_LISTINGS = _PATTERNS | frozenset((f"{pathlib.__name__}.{Path.rglob.__qualname__}", f"{pathlib.__name__}.{Path.iterdir.__qualname__}", "os.listdir", "os.scandir"))
_WILDCARDS = frozenset("*?[")

# --- [OPERATIONS] -----------------------------------------------------------------------


def _single(call: CallExpr, owner: str, /) -> bool:
    """Whether a pattern without wildcards names one path, `Path.glob` matching case as `case_sensitive` states."""
    literal = next((value for name, value in zip(call.arg_names, call.args) if name in {None, "pattern", "pathname"}), None)
    return (
        owner in _PATTERNS
        and isinstance(literal, StrExpr | BytesExpr)
        and _WILDCARDS.isdisjoint(literal.value)
        and (owner != _PATH_GLOB or all(is_true_literal(value) for name, value in zip(call.arg_names, call.args) if name == "case_sensitive"))
    )


def _listing(expression: Expression, /) -> Expression | None:
    """The listing an expression reads: itself, or the first one a generator or list comprehension iterates."""
    match expression:
        case GeneratorExpr(sequences=sequences) | ListComprehension(generator=GeneratorExpr(sequences=sequences)):
            return next(filter(None, map(_listing, sequences)), None)
        case CallExpr(callee=callee) if (owner := resolved(callee)) in _LISTINGS and not _single(expression, owner):
            return expression
        case _:
            return None


# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorUnorderedEntry(Rule):
    """Path taken from a filesystem listing by position, which another machine or run fills with another entry.

    Bad:

    ```
    entry = next(folder.glob("*.log"))
    ```

    Good:

    ```
    entry = folder / log_name
    ```
    """

    code = 120
    categories = ("iterable",)

    @override
    @classmethod
    def found(cls, file: File, /) -> Iterable[Self]:
        """Reports each listing read at an index, through `next` or `pop`, as the last item of an unpacking, or by a loop leaving at its first entry."""
        taken: Iterable[tuple[Context, Expression]] = chain(
            firsts(file),
            ((found, found.base) for found in file.nodes(IndexExpr) if isinstance(found.index.expr if isinstance(found.index, UnaryExpr) and found.index.op == "-" else found.index, IntExpr)),
            ((call, call.callee.expr) for call in file.named("pop") if isinstance(call.callee, MemberExpr) and len(call.args) <= 1),
            (
                (found, found.rvalue)
                for found in file.nodes(AssignmentStmt)
                for target in found.lvalues
                if len(found.lvalues) == 1 and isinstance(target, TupleExpr | ListExpr) and len(target.items) == 2 and isinstance(target.items[0], StarExpr)
            ),
        )
        looped = ((found, found.expr) for found in file.nodes(ForStmt) if found.else_body is None and any(isinstance(step, ReturnStmt | BreakStmt) for step in found.body.body))
        listings = chain(((found, _listing(copied(source) or source)) for found, source in taken), ((found, _listing(source)) for found, source in looped))
        return (
            cls.at(found, f"Path taken from `{file.line(listing)}` depends on filesystem order, build the known path directly or `match` listed results against `case [<path>]`")
            for found, listing in dict.fromkeys(listings)
            if listing is not None
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorUnorderedEntry",)
