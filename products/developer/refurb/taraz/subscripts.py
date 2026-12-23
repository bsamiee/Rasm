"""Runtime subscripts of classes that gained `__class_getitem__` in Python 3.14, which raise `TypeError` below it."""

from collections.abc import Iterable
import ctypes
from itertools import chain
from typing import override, Self

from mypy.nodes import AssignmentStmt, ClassDef, IndexExpr, NameExpr, RefExpr

from refurb_taraz.edits import Edit
from refurb_taraz.modules import Module
from refurb_taraz.rules import Rule
from refurb_taraz.symbols import fullname, named

# --- [VALUES] ---------------------------------------------------------------------------

_UNSUBSCRIPTABLE = frozenset((*map(fullname, (classmethod, memoryview, slice, staticmethod, ctypes.py_object)), "types.UnionType"))

# --- [ENTRY_POINTS] ---------------------------------------------------------------------


class ErrorUnsubscriptableBuiltin(Rule):
    """Runtime subscript of a class with no `__class_getitem__` before Python 3.14, which raises `TypeError` when evaluated.

    Bad:

    ```
    View = memoryview[int]
    ```

    Good:

    ```
    type View = memoryview[int]
    ```
    """

    code = 109
    categories = ("typing",)

    @override
    @classmethod
    def found(cls, file: Module, /) -> Iterable[Self]:
        """Reports each assigned value or base class subscripting such a class or an alias of one, under the name typeshed declares it by at the checked version."""

        def declared(value: IndexExpr, statement: AssignmentStmt | None) -> tuple[Edit, ...]:
            match statement:
                case AssignmentStmt(lvalues=[NameExpr(name=name)]):
                    return (Edit.of(statement, f"type {name} = {file.text(value)}"),)
                case _:
                    return ()

        sites = (
            chain(((statement.rvalue, statement) for statement in file.nodes(AssignmentStmt)), ((base, None) for definition in file.nodes(ClassDef) for base in definition.base_type_exprs))
            if file.version < (3, 14)
            else ()
        )
        return (
            cls.at(value, f"`{name}` has no `__class_getitem__` before Python 3.14, declare a `type` alias or annotate it unsubscripted", declared(value, statement))
            for value, statement in sites
            if isinstance(value, IndexExpr) and isinstance(value.base, RefExpr) and (name := info.fullname if (info := named(value.base.node)) is not None else value.base.fullname) in _UNSUBSCRIPTABLE
        )
