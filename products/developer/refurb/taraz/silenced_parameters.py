"""Statements discarding a parameter the function never reads."""

from collections.abc import Iterable
from itertools import chain
from typing import override, Self

from mypy.nodes import AssignmentStmt, DelStmt, Expression, FuncDef, ListExpr, NameExpr, Statement, TupleExpr

from .modules import Module
from .rules import Rule
from .traversal import descended, evaluated, walked

# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorSilencedParameter(Rule):
    """Assignment of an unread parameter to a name nothing reads, or its deletion, which hides the unused parameter from its checker.

    Bad:

    ```
    def drawn(layout: UILayout, context: Context) -> None:
        _ = context
        layout.separator()
    ```

    Good:

    ```
    def drawn(layout: UILayout) -> None:
        layout.separator()
    ```
    """

    code = 129
    categories = ("function",)

    @override
    @classmethod
    def found(cls, file: Module, /) -> Iterable[Self]:
        """Reports each statement whose every value is a parameter the function reads nowhere else, bound to names nothing reads or deleted."""
        written = frozenset(target for _, target, _ in file.bindings if isinstance(target, NameExpr))
        bound = {found: tuple(target for held, target, _ in file.bindings if held is found) for found in file.nodes(AssignmentStmt)}

        def parts(value: Expression) -> tuple[Expression, ...]:
            return tuple(part for part in descended((value,), lambda held: held.items if isinstance(held, TupleExpr | ListExpr) else ()) if not isinstance(part, TupleExpr | ListExpr))

        def silenced(function: FuncDef) -> Iterable[tuple[Statement, tuple[NameExpr, ...]]]:
            parameters = frozenset(argument.variable for argument in function.arguments)
            reads = tuple(found for found in walked(function.body, NameExpr) if found not in written)
            discards = tuple(
                (statement, names)
                for statement in evaluated(function.body, AssignmentStmt, DelStmt)
                for values in (parts(statement.expr if isinstance(statement, DelStmt) else statement.rvalue),)
                for names in (tuple(value for value in values if isinstance(value, NameExpr) and value.node in parameters),)
                if names and len(names) == len(values)
                if isinstance(statement, DelStmt) or all(isinstance(target, NameExpr) and not any(read.node is target.node for read in reads) for target in bound[statement])
            )
            held = frozenset(chain.from_iterable(names for _, names in discards))
            return ((statement, names) for statement, names in discards if not any(read.node is name.node and read not in held for name in names for read in reads))

        return (
            cls.at(
                statement,
                f"`{file.line(statement)}` discards unread parameter `{', '.join(value.name for value in values)}`, delete the statement, the parameter, and its call arguments, mark an override `@typing.override`, or prefix a host callback parameter with `_`",
            )
            for function in file.nodes(FuncDef)
            for statement, values in silenced(function)
        )
