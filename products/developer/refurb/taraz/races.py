"""Existence tests racing the file operation they guard."""

from collections.abc import Iterable
from itertools import chain
import os
from pathlib import Path
import shutil
from typing import override, Self

from mypy.nodes import (
    AssignmentExpr,
    AssignmentStmt,
    AwaitExpr,
    Block,
    BreakStmt,
    CallExpr,
    ConditionalExpr,
    ContinueStmt,
    Expression,
    IfStmt,
    ListExpr,
    MemberExpr,
    Node,
    OpExpr,
    RaiseStmt,
    ReturnStmt,
    StarExpr,
    Statement,
    TupleExpr,
    UnaryExpr,
)

from .rules import File, Rule
from .symbols import fullname, resolved
from .traversal import descended, evaluated, inert, same

# --- [CONSTANTS] ------------------------------------------------------------------------

_PATHS = (f"pathlib.{Path.__name__}", "anyio._core._fileio.Path")
_OS_PATHS = ("os.path", "genericpath", "posixpath", "ntpath")
_EXISTENCE = frozenset(("os.access", *(f"{owner}.{name}" for owner in _OS_PATHS for name in (os.path.exists.__name__, os.path.lexists.__name__))))
_METHODS = frozenset(
    f"{owner}.{name}"
    for owner in _PATHS
    for name in ("read_bytes", "read_text", "open", "readlink", "iterdir", "stat", "lstat", "owner", "group", "unlink", "rmdir", "rename", "replace", "chmod", "copy", "copy_into", "move", "move_into")
)
_FUNCTIONS = frozenset((
    "builtins.open",
    "io.open",
    "zipfile.ZipFile",
    f"{shutil.__name__}.rmtree",
    *map(fullname, (shutil.copy, shutil.copyfile, shutil.copytree, shutil.copy2, shutil.copymode, shutil.copystat, shutil.move)),
    *(f"os.{name}" for name in ("remove", "removedirs", "unlink", "rmdir", "rename", "renames", "replace", "stat", "lstat", "listdir", "scandir", "readlink", "chmod", "chown", "utime", "truncate")),
    *(f"{owner}.{name}" for owner in _OS_PATHS for name in ("getsize", "getatime", "getmtime", "getctime")),
))

# --- [OPERATIONS] -----------------------------------------------------------------------


def _probed(test: Expression, /) -> tuple[Expression, ...]:
    """The path a filesystem existence or accessibility test reads."""
    match test:
        case AwaitExpr(expr=inner):
            return _probed(inner)
        case CallExpr(callee=MemberExpr(expr=path, name="exists") as callee) if resolved(callee).removesuffix(".exists") in _PATHS:
            return (path,)
        case CallExpr(callee=callee, args=[path, *_]) if resolved(callee) in _EXISTENCE:
            return (path,)
        case _:
            return ()


def _paths(test: Expression, /, *, present: bool) -> tuple[Expression, ...]:
    """Paths a condition holds present, or absent, through `not`, the operands of `and` for presence, and of `or` for absence."""

    def implied(pair: tuple[Expression, bool]) -> tuple[tuple[Expression, bool], ...]:
        match pair:
            case UnaryExpr(op="not", expr=part), held:
                return ((part, not held),)
            case (OpExpr(op="and", left=left, right=right), True as held) | (OpExpr(op="or", left=left, right=right), False as held):
                return ((left, held), (right, held))
            case _:
                return ()

    return tuple(path for part, held in descended(((test, present),), implied) if held for path in _probed(part) if inert(path))


def _rewriting(target: Expression, path: Expression, /) -> bool:
    """Whether assigning a target changes what a path names."""
    match target, path:
        case ((TupleExpr(items=parts) | ListExpr(items=parts)), _):
            return any(_rewriting(part, path) for part in parts)
        case StarExpr(expr=part), _:
            return _rewriting(part, path)
        case _, MemberExpr(expr=owner):
            return same(target, path) or _rewriting(target, owner)
        case _:
            return same(target, path)


# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorRacingTest(Rule):
    """Existence test guarding an operation on the same path, which another process can create or remove between the two.

    Bad:

    ```
    if path.exists():
        text = path.read_text()
    ```

    Good:

    ```
    text = catch(Path.read_text, exception=OSError)(path)
    ```
    """

    code = 126
    categories = ("readability",)

    @override
    @classmethod
    def found(cls, file: File, /) -> Iterable[Self]:
        """Reports each test whose branch operates on the path it holds present, and each `if` leaving its block for an absent path its later siblings operate on."""

        def operated(scopes: Iterable[Node], path: Expression) -> bool:
            """Whether a resolved filesystem operation reads the tested path before an assignment changes it."""
            found = tuple(chain.from_iterable(evaluated(scope, CallExpr, AssignmentStmt, AssignmentExpr) for scope in scopes))
            changed = min(
                (
                    (assignment.end_line or assignment.line, assignment.end_column or assignment.column)
                    for assignment in found
                    if not isinstance(assignment, CallExpr)
                    for target in (assignment.lvalues if isinstance(assignment, AssignmentStmt) else (assignment.target,))
                    if _rewriting(target, path)
                ),
                default=None,
            )

            def reading(call: CallExpr) -> bool:
                match call:
                    case CallExpr(callee=MemberExpr(expr=receiver) as callee) if same(receiver, path):
                        return resolved(callee) in _METHODS
                    case CallExpr(callee=callee, args=[first, *_]) if same(first, path):
                        return resolved(callee) in _FUNCTIONS
                    case _:
                        return False

            return any(reading(call) for call in found if isinstance(call, CallExpr) if changed is None or (call.line, call.column) < changed)

        def exited(body: list[Statement]) -> Iterable[tuple[Node, Expression, tuple[Node, ...]]]:
            return (
                (statement, path, tuple(body[index + 1 :]))
                for index, statement in enumerate(body)
                if isinstance(statement, IfStmt) and statement.else_body is None and isinstance(statement.body[0].body[-1], ReturnStmt | RaiseStmt | ContinueStmt | BreakStmt)
                for path in _paths(statement.expr[0], present=False)
            )

        guarded = chain(
            (
                (found, path, (branch,))
                for found in file.nodes(ConditionalExpr)
                for present, branch in ((True, found.if_expr), (False, found.else_expr))
                for path in _paths(found.cond, present=present)
            ),
            (
                (test, path, (branch,))
                for found in file.nodes(IfStmt)
                for test, taken in zip(found.expr, found.body)
                for present, branch in ((True, taken), (False, found.else_body))
                if branch is not None
                for path in _paths(test, present=present)
            ),
            chain.from_iterable(map(exited, (file.tree.defs, *(block.body for block in file.nodes(Block))))),
        )
        return (
            cls.at(site, f"Existence test on `{file.line(path)}` races the operation it guards, delete the test and run the operation as `catch(<callee>, exception=OSError)(<arguments>)`")
            for site, path in dict.fromkeys((site, path) for site, path, scopes in guarded if operated(scopes, path))
        )
