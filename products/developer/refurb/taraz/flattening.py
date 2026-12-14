"""Flattening through argument unpacking and nested comprehensions."""

from collections.abc import Mapping

from mypy.nodes import Expression, NameExpr
from mypy.types import get_proper_type, Instance
from refurb.checks.common import extract_typeinfo

from .rules import File, Form, Rule
from .symbols import classed, fullname, typed

# --- [CONSTANTS] ------------------------------------------------------------------------

_CONTAINERS = frozenset(map(fullname, (list, tuple, dict, set, frozenset, str, bytes, range)))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _of(expression: Expression, kind: type, /) -> bool:
    return (info := classed(expression)) is not None and info.fullname == fullname(kind)


def _holds_containers(_file: File, _found: Expression, held: Mapping[str, Expression], /) -> bool:
    match typed(held["rows"]):
        case Instance(type=info, args=[item]) if info.fullname in {fullname(list), fullname(tuple)}:
            return (element := extract_typeinfo(get_proper_type(item))) is not None and element.fullname in _CONTAINERS
        case _:
            return False


def _lazy(_file: File, _found: Expression, held: Mapping[str, Expression], /) -> bool:
    return isinstance(held["item"], NameExpr) and isinstance(held["row"], NameExpr)


def _eager(file: File, found: Expression, held: Mapping[str, Expression], /) -> bool:
    return _lazy(file, found, held) and (info := classed(held["row"])) is not None and info.fullname in _CONTAINERS


def _merged(_file: File, _found: Expression, held: Mapping[str, Expression], /) -> bool:
    match held:
        case {"key": NameExpr(node=key), "value": NameExpr(node=value), "row": NameExpr() as row}:
            return key is not value and _of(row, dict)
        case _:
            return False


# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorChainFlattening(Rule):
    """Flatten immutable rows with `chain.from_iterable` or use comprehension unpacking on Python 3.15 when it preserves the result and consumption.

    Bad:

    ```
    flat = list(chain.from_iterable(rows))
    merged = {key: value for row in rows for key, value in row.items()}
    ```

    Good:

    ```
    flat = [*row for row in rows]
    merged = {**row for row in rows}
    ```
    """

    code = 107
    categories = ("iterable",)
    forms = (
        Form(
            "itertools.chain(*rows)",
            "itertools.chain.from_iterable(rows)",
            "Call `{}` to flatten the immutable outer tuple without expanding arguments",
            lambda _file, _found, held: _of(held["rows"], tuple),
        ),
        *(
            Form(before, after, "Flatten through comprehension unpacking `{}`", holds, (3, 15))
            for before, after, holds in (
                ("list(itertools.chain.from_iterable(rows))", "[*row for row in rows]", _holds_containers),
                ("set(itertools.chain.from_iterable(rows))", "{*row for row in rows}", _holds_containers),
                ("[item for row in rows for item in row]", "[*row for row in rows]", _eager),
                ("{item for row in rows for item in row}", "{*row for row in rows}", _eager),
                ("(item for row in rows for item in row)", "(*row for row in rows)", _lazy),
                ("{key: value for row in rows for key, value in row.items()}", "{**row for row in rows}", _merged),
            )
        ),
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorChainFlattening",)
