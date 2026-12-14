"""Module bindings that give existing declarations another name."""

from collections import Counter
from collections.abc import Iterable
from itertools import chain
from typing import override, Self

from mypy.nodes import (
    AssignmentExpr,
    AssignmentStmt,
    Decorator,
    DelStmt,
    Expression,
    ForStmt,
    FuncDef,
    GDEF,
    ListExpr,
    MemberExpr,
    MypyFile,
    NameExpr,
    Node,
    OperatorAssignmentStmt,
    OverloadedFuncDef,
    RefExpr,
    StarExpr,
    TryStmt,
    TupleExpr,
    TypeAlias,
    TypeInfo,
    Var,
    WithStmt,
)
from mypy.patterns import AsPattern, MappingPattern, StarredPattern

from .rules import File, Rule

# --- [OPERATIONS] -----------------------------------------------------------------------


def _bindings(target: Expression | None, value: Expression | None, /) -> Iterable[tuple[RefExpr, Expression | None]]:
    match target, value:
        case NameExpr() as name, _ if name.kind == GDEF:
            return ((name, value),)
        case MemberExpr(expr=RefExpr(node=MypyFile())) as member, _:
            return ((member, None),)
        case TupleExpr(items=names) | ListExpr(items=names), TupleExpr(items=items) | ListExpr(items=items) if len(names) == len(items) and not any(isinstance(name, StarExpr) for name in names):
            return chain.from_iterable(map(_bindings, names, items))
        case TupleExpr(items=names) | ListExpr(items=names), _:
            return chain.from_iterable(_bindings(name, None) for name in names)
        case StarExpr(expr=name), _:
            return _bindings(name, None)
        case _:
            return ()


def _writes(found: Node, /) -> Iterable[tuple[RefExpr, Expression | None]]:
    match found:
        case AssignmentStmt(lvalues=names, rvalue=value, unanalyzed_type=annotation):
            return chain.from_iterable(_bindings(name, value if annotation is None else None) for name in names)
        case TryStmt(vars=names) | WithStmt(target=names):
            return chain.from_iterable(_bindings(name, None) for name in names)
        case (
            AssignmentExpr(target=name)
            | AsPattern(name=name)
            | DelStmt(expr=name)
            | ForStmt(index=name)
            | MappingPattern(rest=name)
            | OperatorAssignmentStmt(lvalue=name)
            | StarredPattern(capture=name)
        ):
            return _bindings(name, None)
        case _:
            return ()


# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorAliasedBinding(Rule):
    """A module binding gives a resolved declaration a second name.

    Bad:

    ```
    from pathlib import Path

    Filename = Path
    ```

    Good:

    ```
    from pathlib import Path
    ```
    """

    code = 115
    categories = ("readability",)

    @override
    @classmethod
    def found(cls, file: File, /) -> Iterable[Self]:
        """Reports relays of typed declarations and final names, including literal unpacking and chained assignments."""
        bindings = tuple(
            chain.from_iterable(map(_writes, file.nodes(AssignmentExpr, AssignmentStmt, AsPattern, DelStmt, ForStmt, MappingPattern, OperatorAssignmentStmt, StarredPattern, TryStmt, WithStmt)))
        )
        writes = Counter(target.fullname for target, _ in bindings)
        alone = {found.lvalues[0]: found for found in file.nodes(AssignmentStmt) if len(found.lvalues) == 1}
        return (
            cls.at(
                target,
                f"`{target.name}` renames `{file.line(source)}`, use the owning declaration directly",
                file.inlined(alone[target], target.node, file.text(source)) if target in alone and target.node is not None else (),
            )
            for target, source in bindings
            if isinstance(target, NameExpr)
            and (isinstance(source, NameExpr) or (isinstance(source, MemberExpr) and isinstance(source.expr, RefExpr) and isinstance(source.expr.node, MypyFile)))
            and writes[target.fullname] == 1
            and (
                (isinstance(source.node, MypyFile | TypeAlias | TypeInfo | FuncDef | OverloadedFuncDef | Decorator) and writes[source.fullname] == 0)
                or (isinstance(source.node, Var) and source.node.is_final and writes[source.fullname] <= 1)
            )
        )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorAliasedBinding",)
