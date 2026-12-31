"""Module cells of mutable collections."""

import collections
from collections.abc import Iterable
from typing import override, Self
import weakref

from mypy.nodes import CallExpr, DictExpr, GDEF, ListExpr, NameExpr

from refurb_taraz.modules import Module
from refurb_taraz.rules import Rule
from refurb_taraz.symbols import fullname, resolved

# --- [VALUES] ---------------------------------------------------------------------------

_EMPTIED = frozenset(map(fullname, (dict, list, set, bytearray)))

_FACTORIES = frozenset(
    map(
        fullname,
        (collections.deque, collections.defaultdict, collections.OrderedDict, collections.Counter, collections.ChainMap, weakref.WeakValueDictionary, weakref.WeakKeyDictionary, weakref.WeakSet),
    )
)

# --- [ENTRY_POINTS] ---------------------------------------------------------------------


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
    def found(cls, file: Module, /) -> Iterable[Self]:
        """Reports each module name bound to an empty mutable collection or a mutable collection factory's result, outside functions."""
        return (
            cls.at(found, f"`{file.line(found)}` holds process state in a module cell, yield state from a scope-owned resource and pass values to reading operations as arguments")
            for found, target, value in file.bindings
            for name in (resolved(value.callee) if isinstance(value, CallExpr) else "",)
            if (isinstance(value, DictExpr | ListExpr) and not value.items) or name in _FACTORIES or (name in _EMPTIED and isinstance(value, CallExpr) and not value.args)
            if isinstance(target, NameExpr) and target.kind == GDEF and target.name != "__all__" and found in file.outer
        )
