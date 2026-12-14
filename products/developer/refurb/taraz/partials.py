"""`functools.partial` values bound as class attributes."""

from collections.abc import Callable, Iterable
from functools import partial
from itertools import chain
from typing import override, Self

from mypy.nodes import AssignmentStmt, CallExpr, ClassDef, Decorator, DictExpr, Expression, FUNC_NO_INFO, FuncDef, ListExpr, MemberExpr, NameExpr, Node, RefExpr, StarExpr, TupleExpr, TypeInfo, Var
from mypy.types import Type

from .edits import Edit
from .rules import File, Rule
from .symbols import classed, fullname
from .traversal import bound, walked

# --- [CONSTANTS] ------------------------------------------------------------------------

_PARTIAL = fullname(partial)

# --- [OPERATIONS] -----------------------------------------------------------------------


def _partial(value: Expression, /) -> bool:
    return isinstance(value, CallExpr) and (info := classed(value)) is not None and info.has_base(_PARTIAL)


def _bindings(target: Expression, value: Expression, selected: Callable[[Expression], bool], /) -> tuple[Expression, ...]:
    """Partial values bound to selected leaves of an assignment."""
    match target, value:
        case ((TupleExpr(items=targets) | ListExpr(items=targets)), (TupleExpr(items=items) | ListExpr(items=items))) if len(targets) == len(items) and not any(
            isinstance(part, StarExpr) for part in targets
        ):
            return tuple(chain.from_iterable(_bindings(part, item, selected) for part, item in zip(targets, items)))
        case _ if selected(target):
            return tuple(filter(_partial, bound((value,))))
        case _:
            return ()


def _named(statement: Node, /, *, record: bool) -> tuple[Expression, ...]:
    """Partial values a class body statement binds by name, less the fields of a record class, or the bare partial decorator of its method."""
    match statement:
        case AssignmentStmt(unanalyzed_type=Type(), lvalues=targets) if record and not any(
            isinstance(target, NameExpr) and isinstance(target.node, Var) and target.node.is_classvar for target in targets
        ):
            return ()
        case AssignmentStmt(lvalues=targets, rvalue=value):
            return tuple(chain.from_iterable(_bindings(target, value, lambda part: isinstance(part, NameExpr)) for target in targets))
        case Decorator(original_decorators=[RefExpr(node=TypeInfo() as info) as head, *_]) if info.has_base(_PARTIAL):
            return (head,)
        case _:
            return ()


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
        functions, classes = file.nodes(FuncDef), file.nodes(ClassDef)
        local = frozenset(chain.from_iterable(walked(function.body, AssignmentStmt, Decorator) for function in functions))
        nested = frozenset(chain.from_iterable(walked(inner.defs, AssignmentStmt, Decorator) for definition in classes for inner in walked(definition.defs, ClassDef)))
        owners = frozenset(
            function.arguments[0].variable for function in functions if function.arguments and function.info is not FUNC_NO_INFO and (function.is_class or function.name == "__init_subclass__")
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

        attributes = (
            (value, definition.info.is_enum)
            for definition in classes
            for statement in walked(definition.defs, AssignmentStmt, Decorator)
            if statement not in local and statement not in nested
            for value in _named(statement, record="dataclass" in definition.info.metadata)
        )
        assigned = (
            (value, True)
            for found in file.nodes(AssignmentStmt)
            for target in found.lvalues
            for value in _bindings(target, found.rvalue, lambda part: isinstance(part, MemberExpr) and owner(part.expr))
        )
        called = ((value, True) for name, call in file.calls(("builtins.setattr", "builtins.type")) for value in filter(_partial, bound(installed(name, call))))
        return (
            cls.at(
                value,
                f"`{file.line(value)}` as a class attribute binds as a method from Python 3.14 and stays unbound below it, wrap it in `staticmethod` for an unbound call or `enum.member` for an enum member, else write `functools.partialmethod`",
                () if undecided or file.version >= (3, 14) or not isinstance(value, CallExpr) else (Edit.of(value, f"staticmethod({file.text(value)})"),),
            )
            for value, undecided in dict(chain(assigned, called, attributes)).items()
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorPartialAttribute",)
