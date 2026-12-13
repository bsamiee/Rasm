"""Type tests against RNA collection structs no runtime value matches."""

from mypy.nodes import CallExpr, OpExpr, RefExpr, TupleExpr, TypeAlias, TypeInfo
from mypy.patterns import ClassPattern
from mypy.types import flatten_nested_unions, get_proper_type, Instance

from refurb.error import Error

from ._findings import RasmError
from ._loops import descended

# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorCollectionTypeTest(RasmError):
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


# --- [COMPOSITION] ----------------------------------------------------------------------


def check(node: CallExpr | ClassPattern, errors: list[Error]) -> None:
    """Reports each `isinstance`, `issubclass`, or class pattern naming a struct the stubs derive from both `bpy_prop_collection` and `bpy_struct`, through nested tuples and `|` unions at any depth."""
    match node:
        case CallExpr(callee=RefExpr(fullname="builtins.isinstance" | "builtins.issubclass"), args=[_, tested]) | ClassPattern(class_ref=tested):
            errors.extend(
                ErrorCollectionTypeTest.from_node(reference, f"`{info.fullname}` names a collection declaration, read the collection as its owner's attribute")
                for reference in descended(
                    (tested,),
                    lambda reference: (
                        reference.items if isinstance(reference, TupleExpr) else (reference.left, reference.right) if isinstance(reference, OpExpr) and reference.op == "|" else ()
                    ),
                )
                if isinstance(reference, RefExpr) and isinstance(owner := reference.node, TypeInfo | TypeAlias)
                for found in ((owner,) if isinstance(owner, TypeInfo) else map(get_proper_type, flatten_nested_unions([owner.target])))
                if isinstance(info := found.type if isinstance(found, Instance) else found, TypeInfo) and info.has_base("bpy.types.bpy_prop_collection") and info.has_base("bpy.types.bpy_struct")
            )
        case _:
            pass


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorCollectionTypeTest", "check")
