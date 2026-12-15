"""Blender enum item tuples that drop the item's stored value."""

from collections.abc import Iterable
from typing import override, Self

from mypy.nodes import MemberExpr, NameExpr, TupleExpr

from .edits import Edit
from .rules import File, Rule
from .symbols import classed

# --- [CONSTANTS] ------------------------------------------------------------------------

_FIELDS = ("identifier", "name", "description", "icon", "value")

# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorEnumItemWithoutValue(Rule):
    """Enum item tuple copied from an `EnumPropertyItem` without its value, which Blender replaces with the item's position.

    Bad:

    ```
    items = [(item.identifier, item.name, item.description) for item in source.enum_items]
    ```

    Good:

    ```
    items = [(item.identifier, item.name, item.description, item.icon, item.value) for item in source.enum_items]
    ```
    """

    code = 130
    categories = ("bpy",)

    @override
    @classmethod
    def found(cls, file: File, /) -> Iterable[Self]:
        """Reports each tuple reading an item's identifier, name, and description, with or without its icon, and appends the icon and value it drops."""
        return (
            cls.at(
                found,
                f"`{file.text(found)}` drops `{receiver.name}.value`, and Blender numbers each item by position, build every field of the item",
                (Edit.of(found, f"({', '.join(f'{receiver.name}.{field}' for field in _FIELDS)})"),),
            )
            for found in file.nodes(TupleExpr)
            if isinstance(head := found.items[0] if found.items else None, MemberExpr)
            and isinstance(receiver := head.expr, NameExpr)
            and tuple(item.name if isinstance(item, MemberExpr) and isinstance(item.expr, NameExpr) and item.expr.node is receiver.node else "" for item in found.items) in {_FIELDS[:3], _FIELDS[:4]}
            and (info := classed(receiver)) is not None
            and info.has_base("bpy.types.EnumPropertyItem")
        )
