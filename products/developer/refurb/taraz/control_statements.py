"""Branches, loops, and handlers written as statements where an expression states the same decision."""

from collections.abc import Iterable, Mapping
from functools import singledispatchmethod
from itertools import chain
from types import MappingProxyType
from typing import override, Self

import expression
from mypy.nodes import Block, CallExpr, ComparisonExpr, Decorator, ForStmt, FuncDef, IfStmt, Import, ImportFrom, NameExpr, RefExpr, ReturnStmt, Statement, StrExpr, TryStmt, WhileStmt
from mypy.types import CallableType, get_proper_type, NoneType

from .rules import File, Rule
from .symbols import fullname, resolved
from .traversal import evaluated, walked

# --- [CONSTANTS] ------------------------------------------------------------------------

_KEYWORDS: Mapping[type[Statement], str] = MappingProxyType({IfStmt: "if", ForStmt: "for", WhileStmt: "while", TryStmt: "try"})
_STATEMENTS = tuple(_KEYWORDS)
_CHECKING = frozenset(f"{module}.TYPE_CHECKING" for module in ("typing", "typing_extensions"))
_FAULTS = frozenset((fullname(expression.Error), f"{expression.Nothing.__module__}.NOTHING"))
_REGISTERS = frozenset((f"{fullname(singledispatchmethod)}.register", "functools._SingleDispatchCallable.register"))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _guarding(statement: IfStmt, /) -> bool:
    """Whether a condition tests type checking or the script entry, whose blocks hold imports and the entry call a module runs."""
    match statement.expr:
        case [RefExpr(fullname=name)] if name in _CHECKING:
            return True
        case [ComparisonExpr(operators=["=="], operands=[NameExpr(name="__name__"), StrExpr(value="__main__")])]:
            return True
        case _:
            return False


def _importing(statement: Statement, /) -> bool:
    """Whether a module statement imports a platform's modules alone, under a `sys.platform` test with no alternative, the empty one mypy adds to an always-true test aside."""
    match statement:
        case IfStmt(expr=[ComparisonExpr(operators=["==" | "!="], operands=[platform, StrExpr()])], body=[Block(body=steps)], else_body=None | Block(body=[])) if resolved(platform) == "sys.platform":
            return all(isinstance(step, Import | ImportFrom) for step in steps)
        case _:
            return False


def _faulting(statement: TryStmt, /) -> bool:
    """Whether a handler returns the caught failure as an `Error` or `NOTHING` value."""
    return any(
        (isinstance(returned := found.expr, CallExpr) and resolved(returned.callee) in _FAULTS) or (isinstance(returned, RefExpr) and resolved(returned) in _FAULTS)
        for handler in statement.handlers
        for found in walked(handler, ReturnStmt)
    )


# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorControlStatement(Rule):
    """`if`, `for`, `while`, or `try` statement deciding or repeating a step an expression states.

    Type-checking and script-entry guards, platform import guards, handlers returning the caught failure as a value, and the bodies of `None` host procedures (an override, a pytest hook, or a dispatch registration) keep their statements.

    Bad:

    ```
    def totals(rows: Iterable[Row]) -> tuple[int, ...]:
        found = []
        for row in rows:
            if row.valid:
                found.append(row.total)
        return tuple(found)
    ```

    Good:

    ```
    def totals(rows: Iterable[Row]) -> tuple[int, ...]:
        return tuple(row.total for row in rows if row.valid)
    ```
    """

    code = 127
    categories = ("control-flow",)

    @override
    @classmethod
    def found(cls, file: File, /) -> Iterable[Self]:
        """Reports each statement outside the kept forms, an `elif` once with the `if` holding it."""
        decorated = {found.func: found.original_decorators for found in file.nodes(Decorator)}

        def procedure(function: FuncDef) -> bool:
            returned = get_proper_type(function.type.ret_type) if isinstance(function.type, CallableType) else None
            return isinstance(returned, NoneType) and (
                function.is_explicit_override
                or function.name.startswith("pytest_")
                or any(resolved(decorator.callee if isinstance(decorator, CallExpr) else decorator) in _REGISTERS for decorator in decorated.get(function, ()))
            )

        kept = frozenset(
            chain(
                chain.from_iterable(walked(found, *_STATEMENTS) for found in filter(_guarding, file.nodes(IfStmt))),
                filter(_importing, file.tree.defs),
                filter(_faulting, file.nodes(TryStmt)),
                chain.from_iterable(evaluated(function.body, *_STATEMENTS) for function in file.nodes(FuncDef) if procedure(function)),
                (
                    branch
                    for found in file.nodes(IfStmt)
                    if found.else_body is not None
                    for branch in found.else_body.body[:1]
                    if isinstance(branch, IfStmt) and file.source.text[file.source.offset(branch.line, 0) : file.source.offset(branch.line, branch.column)].split() == ["elif"]
                ),
            )
        )
        return (
            cls.at(
                found,
                f"`{_KEYWORDS[type(found)]}` states control flow as a statement, rebuild it as a comprehension or generator over its inputs, one `match` over the facts it tests, or `catch(...)` around the call that raises",
            )
            for found in file.nodes(*_STATEMENTS)
            if found not in kept
        )
