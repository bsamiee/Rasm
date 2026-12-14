"""Type tests against RNA collection structs no runtime value matches."""

from collections.abc import Iterable
from typing import override, Self

from mypy.nodes import OpExpr, RefExpr, TupleExpr, TypeAlias, TypeInfo
from mypy.patterns import ClassPattern
from mypy.types import flatten_nested_unions, get_proper_type, Instance

from .rules import File, Rule
from .traversal import descended

# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorCollectionTypeTest(Rule):
    """Type test against an RNA collection struct no `bpy_prop_collection` value matches in place of a read through the owner.

    Bad:

    ```
    if isinstance(stack, bpy.types.ObjectModifiers):
        stack.move(before, index)
    ```

    Good:

    ```
    item.modifiers.move(before, index)
    ```
    """

    code = 105
    categories = ("bpy",)

    @override
    @classmethod
    def found(cls, file: File, /) -> Iterable[Self]:
        """Reports each `isinstance`, `issubclass`, or class pattern naming a struct the stubs derive from both `bpy_prop_collection` and `bpy_struct`, through nested tuples and `|` unions at any depth."""
        return (
            cls.at(reference, f"`{info.fullname}` names a collection declaration, read the collection as its owner's attribute")
            for reference in descended(
                (
                    *(call.args[1] for _, call in file.calls(("builtins.isinstance", "builtins.issubclass")) if len(call.args) == 2),
                    *(pattern.class_ref for pattern in file.nodes(ClassPattern)),
                ),
                lambda part: part.items if isinstance(part, TupleExpr) else (part.left, part.right) if isinstance(part, OpExpr) and part.op == "|" else (),
            )
            if isinstance(reference, RefExpr) and isinstance(owner := reference.node, TypeInfo | TypeAlias)
            for found in ((owner,) if isinstance(owner, TypeInfo) else map(get_proper_type, flatten_nested_unions([owner.target])))
            if isinstance(info := found.type if isinstance(found, Instance) else found, TypeInfo) and info.has_base("bpy.types.bpy_prop_collection") and info.has_base("bpy.types.bpy_struct")
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorCollectionTypeTest",)
