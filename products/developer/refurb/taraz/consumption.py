"""Forms consuming a collection: whole copies, first-item reads, and comparisons of a count against emptiness."""

from collections.abc import Iterator
from itertools import chain

from mypy.nodes import Expression

from .rules import File

# --- [CONSTANTS] ------------------------------------------------------------------------

COPIES = ("list(source)", "tuple(source)", "[*source]", "(*source,)")

# --- [OPERATIONS] -----------------------------------------------------------------------


def firsts(file: File, /) -> Iterator[tuple[Expression, Expression]]:
    """Each read of a collection's first item, with the collection."""
    return ((found, held["source"]) for found, held in file.matches("next(iter(source))", "next(iter(source), other)", "next(source)", "next(source, other)", "source[0]", "source.pop(0)"))


def populations(file: File, /) -> Iterator[tuple[Expression, Expression, bool]]:
    """Each comparison of a count against zero or one, with the count and whether the comparison holds for a populated collection."""
    return chain(
        ((found, held["count"], True) for found, held in file.matches("count > 0", "count != 0", "count >= 1", "0 < count", "0 != count", "1 <= count")),
        ((found, held["count"], False) for found, held in file.matches("count == 0", "count <= 0", "count < 1", "0 == count", "0 >= count", "1 > count")),
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("COPIES", "firsts", "populations")
