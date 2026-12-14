"""Module cells of mutable collections."""

import collections
from collections.abc import Iterable
from typing import override, Self
import weakref

from mypy.nodes import CallExpr, DictExpr, Expression, GDEF, ListExpr, NameExpr, RefExpr

from .rules import File, Rule
from .symbols import fullname

# --- [CONSTANTS] ------------------------------------------------------------------------

_EMPTIED = frozenset(map(fullname, (dict, list, set, bytearray)))
_FACTORIES = frozenset(
    map(
        fullname,
        (collections.deque, collections.defaultdict, collections.OrderedDict, collections.Counter, collections.ChainMap, weakref.WeakValueDictionary, weakref.WeakKeyDictionary, weakref.WeakSet),
    )
)

# --- [OPERATIONS] -----------------------------------------------------------------------


def _emptied(value: Expression, /) -> bool:
    """Whether a value is an empty mutable collection or a mutable collection factory's result."""
    match value:
        case DictExpr(items=[]) | ListExpr(items=[]):
            return True
        case CallExpr(callee=RefExpr(fullname=name), args=arguments):
            return name in _FACTORIES or (name in _EMPTIED and not arguments)
        case _:
            return False


# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorModuleCell(Rule):
    """Module statement binding a mutable collection that fills as the process runs, so every caller and test shares one state.

    Bad:

    ```
    _seen: dict[str, int] = {}
    ```

    Good:

    ```
    @contextmanager
    def session() -> Iterator[Session]: ...
    ```
    """

    code = 113
    categories = ("readability",)

    @override
    @classmethod
    def found(cls, file: File, /) -> Iterable[Self]:
        """Reports each module name bound to an empty mutable collection or a mutable collection factory's result, outside functions."""
        return (
            cls.at(found, f"`{file.line(found)}` holds process state in a module cell, yield state from a scope-owned resource and pass values to reading operations as arguments")
            for found, target, value in file.bindings
            if value is not None and _emptied(value) and isinstance(target, NameExpr) and target.kind == GDEF and target.name != "__all__" and found not in file.local
        )
