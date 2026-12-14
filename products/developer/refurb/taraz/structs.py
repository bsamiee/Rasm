"""Mutable `msgspec.Struct` records and mutable fields of frozen ones."""

from collections.abc import Iterable, MutableMapping, MutableSequence, MutableSet
from typing import override, Self

import msgspec
from mypy.nodes import AssignmentStmt, ClassDef, Context, NameExpr, TypeAlias, Var
from mypy.types import get_proper_type, Instance, TupleType, Type, TypeAliasType, UnionType, UnpackType
from refurb.checks.common import is_true_literal

from .rules import File, Rule
from .symbols import fullname

# --- [CONSTANTS] ------------------------------------------------------------------------

_STRUCT = fullname(msgspec.Struct)
_MUTABLE = tuple(f"typing.{kind.__name__}" for kind in (MutableMapping, MutableSequence, MutableSet))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _mutable(part: Type, /, *within: TypeAlias) -> bool:
    """Whether a type holds a mutable collection at any depth, a `functools.partial` result aside."""
    match part:
        case TypeAliasType(alias=alias) if alias is not None and alias not in within:
            return _mutable(get_proper_type(part), *within, alias)
        case Instance(type=info, args=args):
            return any(info.has_base(base) for base in _MUTABLE) or (not info.has_base("functools.partial") and any(_mutable(arg, *within) for arg in args))
        case TupleType(items=items) | UnionType(items=items):
            return any(_mutable(item, *within) for item in items)
        case UnpackType(type=item):
            return _mutable(item, *within)
        case _:
            return False


# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorMutableStruct(Rule):
    """`msgspec.Struct` left mutable, or a frozen one's field holding a mutable collection.

    Bad:

    ```
    class Job(msgspec.Struct):
        steps: list[str]
    ```

    Good:

    ```
    class Job(msgspec.Struct, frozen=True):
        steps: tuple[str, ...]
    ```
    """

    code = 112
    categories = ("class",)

    @override
    @classmethod
    def found(cls, file: File, /) -> Iterable[Self]:
        """Reports each mutable struct, and each mutable collection field of a frozen one, `frozen` being the option the first class in its resolution order sets."""

        def faults(definition: ClassDef) -> Iterable[tuple[Context, str]]:
            frozen = next((is_true_literal(value) for base in definition.info.mro if (value := base.defn.keywords.get("frozen")) is not None), False)
            return (
                (
                    (statement, f"`{file.line(statement)}` leaves a field of a frozen `msgspec.Struct` mutable, use `tuple`, `frozenset`, or `Mapping` for collection values")
                    for statement in definition.defs.body
                    if isinstance(statement, AssignmentStmt) and statement.type is not None and _mutable(statement.type)
                    if any(isinstance(target, NameExpr) and isinstance(target.node, Var) and not target.node.is_classvar for target in statement.lvalues)
                )
                if frozen
                else ((definition, f"`{definition.name}` leaves a `msgspec.Struct` record mutable, declare `frozen=True` or hold changing state in a slotted class"),)
            )

        return (cls.at(site, message) for definition in file.nodes(ClassDef) if definition.info.has_base(_STRUCT) and definition.info.fullname != _STRUCT for site, message in faults(definition))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorMutableStruct",)
