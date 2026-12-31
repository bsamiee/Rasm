"""Flattening through argument unpacking and nested comprehensions."""

from collections.abc import Mapping

from mypy.nodes import Expression, GeneratorExpr, NameExpr
from mypy.types import get_proper_type, Instance
from refurb.checks.common import extract_typeinfo

from refurb_taraz.modules import Module
from refurb_taraz.rules import Form, Rule
from refurb_taraz.symbols import classed, fullname, typed

# --- [VALUES] ---------------------------------------------------------------------------

_CONTAINERS = frozenset(map(fullname, (list, tuple, dict, set, frozenset, str, bytes, range)))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _unpacked(_file: Module, found: Expression, held: Mapping[str, Expression], /) -> bool:
    """Unpacking preserves a generator's laziness and the eager forms' traversal of builtin rows."""
    match held:
        case {"key": NameExpr(node=key), "value": NameExpr(node=value), "row": NameExpr() as row}:
            return key is not value and (info := classed(row)) is not None and info.fullname == fullname(dict)
        case {"item": NameExpr(), "row": NameExpr() as row}:
            return isinstance(found, GeneratorExpr) or ((info := classed(row)) is not None and info.fullname in _CONTAINERS)
        case {"rows": rows} if isinstance(source := typed(rows), Instance) and source.type.fullname in {fullname(list), fullname(tuple)} and len(source.args) == 1:
            return (element := extract_typeinfo(get_proper_type(source.args[0]))) is not None and element.fullname in _CONTAINERS
        case _:
            return False


# --- [ENTRY_POINTS] ---------------------------------------------------------------------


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
            lambda _file, _found, held: (info := classed(held["rows"])) is not None and info.fullname == fullname(tuple),
        ),
        *(
            Form(before, after, "Flatten through comprehension unpacking `{}`", _unpacked, (3, 15))
            for before, after in (
                ("list(itertools.chain.from_iterable(rows))", "[*row for row in rows]"),
                ("set(itertools.chain.from_iterable(rows))", "{*row for row in rows}"),
                ("[item for row in rows for item in row]", "[*row for row in rows]"),
                ("{item for row in rows for item in row}", "{*row for row in rows}"),
                ("(item for row in rows for item in row)", "(*row for row in rows)"),
                ("{key: value for row in rows for key, value in row.items()}", "{**row for row in rows}"),
            )
        ),
    )
