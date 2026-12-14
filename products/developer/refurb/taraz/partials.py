"""`functools.partial` values bound as class attributes."""

from collections.abc import Iterable
from functools import partial
from itertools import chain
from typing import override, Self

from mypy.nodes import AssignmentStmt, CallExpr, ClassDef, Decorator, DictExpr, Expression, FUNC_NO_INFO, FuncDef, MemberExpr, NameExpr, RefExpr, TypeInfo, Var

from .edits import Edit
from .rules import File, Rule
from .symbols import classed, fullname
from .traversal import bound, walked

# --- [CONSTANTS] ------------------------------------------------------------------------

_PARTIAL = fullname(partial)

# --- [OPERATIONS] -----------------------------------------------------------------------


def _partial(value: Expression, /) -> bool:
    return isinstance(value, CallExpr) and (info := classed(value)) is not None and info.has_base(_PARTIAL)


def _field(statement: AssignmentStmt, /) -> bool:
    """Whether a record class takes an annotated name as a field."""
    return statement.unanalyzed_type is not None and not any(isinstance(target, NameExpr) and isinstance(target.node, Var) and target.node.is_classvar for target in statement.lvalues)


# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorPartialAttribute(Rule):
    """`functools.partial` bound as a class attribute, which stays unbound below Python 3.14 and binds as a method from it.

    Bad:

    ```
    class Codec:
        decode = partial(convert, strict=True)
    ```

    Good:

    ```
    class Codec:
        decode = staticmethod(partial(convert, strict=True))
    ```
    """

    code = 124
    categories = ("class",)

    @override
    @classmethod
    def found(cls, file: File, /) -> Iterable[Self]:
        """Reports each partial a class body binds outside a record field, and each one bound onto a class by attribute, `setattr`, or the namespace of a `type` call."""
        owners = frozenset(
            function.arguments[0].variable
            for function in file.nodes(FuncDef)
            if function.arguments and function.info is not FUNC_NO_INFO and (function.is_class or function.name == "__init_subclass__")
        )

        def owner(target: Expression) -> bool:
            """Whether an expression names a class: a reference to it, or the class parameter of a class method or `__init_subclass__`."""
            return isinstance(target, RefExpr) and (isinstance(target.node, TypeInfo) or (isinstance(target.node, Var) and target.node in owners))

        def installed(name: str, call: CallExpr) -> tuple[Expression, ...]:
            match name, call.args:
                case "builtins.setattr", [target, _, value] if owner(target):
                    return (value,)
                case "builtins.type", [_, _, DictExpr(items=items)]:
                    return tuple(value for _, value in items)
                case "builtins.type", [_, _, CallExpr(callee=RefExpr(fullname="builtins.dict"), args=values)]:
                    return tuple(values)
                case _:
                    return ()

        bodies = {
            statement: found.info for found in sorted(file.nodes(ClassDef), key=lambda found: found.line) for statement in walked(found.defs, AssignmentStmt, Decorator) if statement not in file.local
        }
        attributes = (
            (value, bodies[found].is_enum)
            for found, target, value in file.bindings
            if value is not None and found in bodies and isinstance(target, NameExpr) and not ("dataclass" in bodies[found].metadata and _field(found))
        )
        decorated = (
            (head, True)
            for found in bodies
            if isinstance(found, Decorator)
            for head in found.original_decorators[:1]
            if isinstance(head, RefExpr) and isinstance(head.node, TypeInfo) and head.node.has_base(_PARTIAL)
        )
        assigned = ((value, True) for _, target, value in file.bindings if value is not None and isinstance(target, MemberExpr) and owner(target.expr))
        called = ((value, True) for name, call in file.calls(("builtins.setattr", "builtins.type")) for value in installed(name, call))
        partials = ((part, undecided) for value, undecided in chain(assigned, called, attributes) for part in bound((value,)) if _partial(part))
        return (
            cls.at(
                value,
                f"`{file.line(value)}` as a class attribute binds as a method from Python 3.14 and stays unbound below it, wrap it in `staticmethod` for an unbound call or `enum.member` for an enum member, else write `functools.partialmethod`",
                () if undecided or file.version >= (3, 14) or not isinstance(value, CallExpr) else (Edit.of(value, f"staticmethod({file.text(value)})"),),
            )
            for value, undecided in dict(chain(partials, decorated)).items()
        )
