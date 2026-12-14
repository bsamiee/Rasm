"""Blender registration of classes whose property declarations it skips."""

from collections.abc import Iterable
from typing import override, Self

from mypy.nodes import AssignmentStmt, RefExpr, TypeInfo
from mypy.types import UnboundType

from .rules import File, Rule
from .traversal import descended

# --- [CONSTANTS] ------------------------------------------------------------------------

_ANNOTATED = frozenset(("typing.Annotated", "typing_extensions.Annotated"))

# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorAnnotatedRegistration(Rule):
    """Blender registers a class whose properties `Annotated` declares and creates none of them, as it reads `__annotations__` values as property definitions.

    Bad:

    ```
    class Settings(bpy.types.PropertyGroup):
        width: Annotated[float, bpy.props.FloatProperty()]


    bpy.utils.register_class(Settings)
    ```

    Good:

    ```
    class Settings(bpy.types.PropertyGroup):
        width: bpy.props.FloatProperty()
    ```
    """

    code = 118
    categories = ("bpy",)

    @override
    @classmethod
    def found(cls, file: File, /) -> Iterable[Self]:
        """Reports each `bpy.utils.register_class` of a class of the module annotating a field with `Annotated` anywhere in its declared type."""

        def annotated(part: UnboundType) -> bool:
            head, dot, rest = part.name.partition(".")
            return head in file.tree.names and f"{file.tree.names[head].fullname}{dot}{rest}" in _ANNOTATED

        return (
            cls.at(
                call,
                f"`{file.line(call.callee)}({file.line(registered)})` registers `Annotated` property declarations, which Blender skips without an error, annotate each property with its `bpy.props` call, as Blender reads `__annotations__` values as property definitions",
            )
            for _, call in file.calls(("bpy.utils.register_class",))
            for registered in call.args[:1]
            if isinstance(registered, RefExpr)
            and isinstance(declaration := registered.node, TypeInfo)
            and declaration.module_name == file.tree.fullname
            and any(
                isinstance(part, UnboundType) and annotated(part)
                for part in descended(
                    (statement.unanalyzed_type for statement in declaration.defn.defs.body if isinstance(statement, AssignmentStmt) and statement.unanalyzed_type is not None),
                    lambda part: part.args if isinstance(part, UnboundType) else (),
                )
            )
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorAnnotatedRegistration",)
