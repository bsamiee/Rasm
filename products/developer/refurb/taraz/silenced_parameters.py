"""Statements discarding a parameter the function never reads."""

from collections.abc import Iterable
from itertools import groupby
from typing import override, Self

from mypy.nodes import AssignmentStmt, DelStmt, Expression, FuncDef, ListExpr, NameExpr, Statement, TupleExpr

from refurb_taraz.modules import Module
from refurb_taraz.rules import Rule
from refurb_taraz.traversal import descended, evaluated, walked

# --- [ENTRY_POINTS] ---------------------------------------------------------------------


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
        bound = {statement: tuple(target for _, target, _ in entries) for statement, entries in groupby(file.bindings, key=lambda entry: entry[0])}

        def parts(value: Expression) -> tuple[Expression, ...]:
            return tuple(part for part in descended((value,), lambda held: held.items if isinstance(held, TupleExpr | ListExpr) else ()) if not isinstance(part, TupleExpr | ListExpr))

        def silenced(function: FuncDef) -> Iterable[tuple[Statement, tuple[NameExpr, ...]]]:
            parameters = frozenset(argument.variable for argument in function.arguments)
            reads = frozenset(walked(function.body, NameExpr)) - written
            used = frozenset(read.node for read in reads)
            discards = tuple(
                (statement, names)
                for statement in evaluated(function.body, AssignmentStmt, DelStmt)
                for values in (parts(statement.expr if isinstance(statement, DelStmt) else statement.rvalue),)
                for names in (tuple(value for value in values if isinstance(value, NameExpr) and value.node in parameters),)
                if names and len(names) == len(values)
                if isinstance(statement, DelStmt) or all(isinstance(target, NameExpr) and target.node not in used for target in bound.get(statement, ()))
            )
            held = frozenset(name for _, names in discards for name in names)
            remaining = frozenset(read.node for read in reads - held)
            return ((statement, names) for statement, names in discards if remaining.isdisjoint(name.node for name in names))

        return (
            cls.at(
                statement,
                f"`{file.line(statement)}` discards unread parameter `{', '.join(value.name for value in values)}`, delete the statement, the parameter, and its call arguments, mark an override `@typing.override`, or prefix a host callback parameter with `_`",
            )
            for function in file.nodes(FuncDef)
            for statement, values in silenced(function)
        )
