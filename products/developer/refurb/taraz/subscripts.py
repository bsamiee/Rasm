"""Runtime subscripts of classes that gained `__class_getitem__` in Python 3.14, which raise `TypeError` below it."""

from collections.abc import Iterable
import ctypes
from typing import override, Self

from mypy.nodes import AssignmentStmt, ClassDef, IndexExpr, NameExpr, RefExpr, TypeAlias
from mypy.types import get_proper_type, Instance

from .edits import Edit
from .rules import File, Rule
from .symbols import fullname

# --- [CONSTANTS] ------------------------------------------------------------------------

_UNSUBSCRIPTABLE = frozenset((*map(fullname, (classmethod, memoryview, slice, staticmethod, ctypes.py_object)), "types.UnionType"))

# --- [ERRORS] ---------------------------------------------------------------------------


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
    def found(cls, file: File, /) -> Iterable[Self]:
        """Reports each assigned value or base class subscripting such a class or an alias of one, under the name typeshed declares it by at the checked version."""

        def named(reference: RefExpr) -> str:
            match reference.node:
                case TypeAlias(target=target) if isinstance(proper := get_proper_type(target), Instance):
                    return proper.type.fullname
                case _:
                    return reference.fullname

        def declared(statement: AssignmentStmt) -> tuple[Edit, ...]:
            match statement.lvalues:
                case [NameExpr(name=name)]:
                    return (Edit.of(statement, f"type {name} = {file.text(statement.rvalue)}"),)
                case _:
                    return ()

        sites = (
            ()
            if file.version >= (3, 14)
            else (*((statement.rvalue, declared(statement)) for statement in file.nodes(AssignmentStmt)), *((base, ()) for definition in file.nodes(ClassDef) for base in definition.base_type_exprs))
        )
        return (
            cls.at(value, f"`{name}` has no `__class_getitem__` before Python 3.14, declare a `type` alias or annotate it unsubscripted", edits)
            for value, edits in sites
            if isinstance(value, IndexExpr) and isinstance(value.base, RefExpr) and (name := named(value.base)) in _UNSUBSCRIPTABLE
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorUnsubscriptableBuiltin",)
