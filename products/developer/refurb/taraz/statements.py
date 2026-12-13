"""Statements whose form hides what they do: a `try` swallowing the error a member write raises, an expression statement discarding the selection or iteration it builds, and an existence test racing the file operation it guards."""

import collections
from itertools import chain
import os
from pathlib import Path
import shutil

from mypy.nodes import (
    AssignmentExpr,
    AssignmentStmt,
    AwaitExpr,
    Block,
    BreakStmt,
    BytesExpr,
    CallExpr,
    ConditionalExpr,
    ContinueStmt,
    DictionaryComprehension,
    Expression,
    ExpressionStmt,
    FloatExpr,
    GeneratorExpr,
    IfStmt,
    IndexExpr,
    IntExpr,
    ListComprehension,
    ListExpr,
    MemberExpr,
    MypyFile,
    NameExpr,
    Node,
    OpExpr,
    PassStmt,
    RaiseStmt,
    RefExpr,
    ReturnStmt,
    SetComprehension,
    SetExpr,
    StarExpr,
    Statement,
    StrExpr,
    TryStmt,
    TupleExpr,
    UnaryExpr,
)
from refurb.error import Error

from .findings import called, Finding, fullname, spelled
from .traversal import Collected, descended, evaluated

# --- [CONSTANTS] ------------------------------------------------------------------------

_REJECTIONS = frozenset(map(fullname, (TypeError, ValueError, AttributeError, KeyError, IndexError, LookupError, OverflowError, RuntimeError)))
_CONSUMERS = frozenset(map(fullname, (frozenset, list, set, tuple, collections.deque)))
_LAZY = frozenset((fullname(filter), "builtins.map"))
_PATH_OWNERS = frozenset((f"pathlib.{Path.__name__}", "anyio._core._fileio.Path"))
_EXISTENCE = frozenset(("os.access", *(f"{owner}.{name}" for owner in ("os.path", "genericpath", "posixpath", "ntpath") for name in (os.path.exists.__name__, os.path.lexists.__name__))))
_METHODS = frozenset((
    "read_bytes",
    "read_text",
    "open",
    "readlink",
    "iterdir",
    "stat",
    "lstat",
    "owner",
    "group",
    "unlink",
    "rmdir",
    "rename",
    "replace",
    "chmod",
    "copy",
    "copy_into",
    "move",
    "move_into",
))
_FUNCTIONS = frozenset((
    "builtins.open",
    "io.open",
    "zipfile.ZipFile",
    f"{shutil.__name__}.rmtree",
    *map(fullname, (shutil.copy, shutil.copyfile, shutil.copytree, shutil.copy2, shutil.copymode, shutil.copystat, shutil.move)),
    *(f"os.{name}" for name in ("remove", "removedirs", "unlink", "rmdir", "rename", "renames", "replace", "stat", "lstat", "listdir", "scandir", "readlink", "chmod", "chown", "utime", "truncate")),
    *(f"{owner}.{name}" for owner in ("os.path", "genericpath") for name in ("getsize", "getatime", "getmtime", "getctime")),
))

# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorStatementForm(Finding):
    """Statement whose form hides its effect: a `try` swallowing the rejection a member write raises, an expression statement discarding the selection or iteration it builds, or an existence test racing the file operation it guards.

    Bad:

    ```
    try:
        record.width = width
    except ValueError:
        log.warning("rejected")

    [send(row) for row in rows]

    if path.exists():
        text = path.read_text()
    ```

    Good:

    ```
    text = catch(Path.read_text, exception=OSError)(path)
    ```
    """

    code = 114
    categories = ("readability",)


# --- [OPERATIONS] -----------------------------------------------------------------------


def _written(value: Expression, /) -> bool:
    """Whether a value is written as stated: a name, a literal, a plain string, or an attribute chain, negation, tuple, or list of them holding no call, subscript, operation, or await."""
    match value:
        case NameExpr() | IntExpr() | FloatExpr() | StrExpr() | BytesExpr():
            return True
        case MemberExpr(expr=part) | UnaryExpr(expr=part):
            return _written(part)
        case TupleExpr(items=items) | ListExpr(items=items):
            return all(map(_written, items))
        case _:
            return False


# --- [COMPOSITION] ----------------------------------------------------------------------


def check(node: MypyFile, errors: list[Error]) -> None:
    """Reports each `try` of member writes alone whose rejection handler neither raises, passes, nor reads the error, each expression statement discarding a conditional, boolean operation, comprehension, or consumed iteration, and each existence test on a path guarding an operation on it."""
    nodes = Collected(node, (AssignmentStmt, Block, ConditionalExpr, ExpressionStmt, IfStmt, TryStmt)).nodes

    def write(statement: Statement) -> bool:
        """Whether a statement writes a stated value to a member or item of a held path, directly or through `setattr`."""
        match statement:
            case AssignmentStmt(lvalues=[MemberExpr(expr=NameExpr() | MemberExpr() as held)], rvalue=value):
                return _written(held) and _written(value)
            case AssignmentStmt(lvalues=[IndexExpr(base=NameExpr() | MemberExpr() as held, index=index)], rvalue=value):
                return _written(held) and _written(index) and _written(value)
            case ExpressionStmt(expr=CallExpr(callee=RefExpr(fullname="builtins.setattr"), args=[_, _, value])):
                return _written(value)
            case _:
                return False

    def caught(found: Node) -> tuple[tuple[Node, Statement], ...]:
        match found:
            case TryStmt(body=Block(body=body), types=kinds, vars=names, handlers=handlers) if (
                any(map(write, body))
                and all(
                    write(statement) or isinstance(statement, BreakStmt | ContinueStmt | PassStmt) or (isinstance(statement, ReturnStmt) and (statement.expr is None or _written(statement.expr)))
                    for statement in body
                )
                and any(
                    kind is not None
                    and any(isinstance(part, RefExpr) and part.fullname in _REJECTIONS for part in (kind.items if isinstance(kind, TupleExpr) else (kind,)))
                    and not Collected(handler, (RaiseStmt,)).nodes
                    and not (len(handler.body) == 1 and isinstance(handler.body[0], PassStmt | ContinueStmt))
                    and not (name is not None and any(isinstance(read, NameExpr) and read.node is name.node for read in Collected(handler, (NameExpr,)).nodes))
                    for kind, name, handler in zip(kinds, names, handlers)
                )
            ):
                return ((found, next(filter(write, body))),)
            case _:
                return ()

    def iteration(value: Expression) -> bool:
        match value:
            case GeneratorExpr(is_async=asynchronous):
                return not any(asynchronous)
            case CallExpr(callee=RefExpr(fullname=name)):
                return name in _LAZY
            case _:
                return False

    def dropped(value: Expression) -> bool:
        """Whether a value is a selection or iteration a statement builds to discard: a conditional, a boolean operation, a comprehension, or a collection consuming an iteration."""
        match value:
            case ConditionalExpr() | OpExpr(op="and" | "or") | ListComprehension() | SetComprehension() | DictionaryComprehension():
                return True
            case CallExpr(callee=RefExpr(fullname=name), args=[first, *rest], arg_names=[None, *keywords]) if name in _CONSUMERS and len(rest) <= 1 and None not in keywords:
                return iteration(first) and value.arg_kinds[0].is_positional()
            case ListExpr(items=[StarExpr(expr=part)]) | SetExpr(items=[StarExpr(expr=part)]) | TupleExpr(items=[StarExpr(expr=part)]):
                return iteration(part)
            case _:
                return False

    def discarding(found: Node) -> tuple[Node, ...]:
        match found:
            case ExpressionStmt(expr=value) if dropped(value):
                return (found,)
            case AssignmentStmt(lvalues=[NameExpr(name="_")], rvalue=value) if dropped(value):
                return (found,)
            case _:
                return ()

    def probed(test: Expression) -> Expression | None:
        """The path a filesystem existence or accessibility test reads."""
        match test:
            case AwaitExpr(expr=inner):
                return probed(inner)
            case CallExpr(callee=MemberExpr(expr=path, name="exists") as callee) if called(callee).rpartition(".")[0] in _PATH_OWNERS:
                return path
            case CallExpr(callee=callee, args=[path, *_]) if called(callee) in _EXISTENCE:
                return path
            case _:
                return None

    def paths(test: Expression, *, present: bool) -> tuple[Expression, ...]:
        """Paths a condition holds present, or absent, through `not`, the operands of `and` for presence, and of `or` for absence."""
        return tuple(
            path
            for part, held in descended(
                ((test, present),),
                lambda pair: (
                    ((pair[0].expr, not pair[1]),)
                    if isinstance(pair[0], UnaryExpr) and pair[0].op == "not"
                    else ((pair[0].left, pair[1]), (pair[0].right, pair[1]))
                    if isinstance(pair[0], OpExpr) and pair[0].op == ("and" if pair[1] else "or")
                    else ()
                ),
            )
            if held
            for path in (probed(part),)
            if path is not None
        )

    def same(left: Expression, right: Expression) -> bool:
        match left, right:
            case NameExpr(node=first), NameExpr(node=second):
                return first is not None and first is second
            case MemberExpr(name=first, expr=base), MemberExpr(name=second, expr=other):
                return first == second and same(base, other)
            case _:
                return False

    def rewrites(target: Expression, path: Expression) -> bool:
        return (
            same(target, path)
            or (isinstance(path, MemberExpr) and rewrites(target, path.expr))
            or (isinstance(target, TupleExpr | ListExpr) and any(rewrites(part, path) for part in target.items))
            or (isinstance(target, StarExpr) and rewrites(target.expr, path))
        )

    def reads(scopes: tuple[Node, ...], path: Expression) -> bool:
        """Whether a resolved filesystem operation reads the tested binding."""
        relevant = tuple(found for scope in scopes for found in evaluated(scope, CallExpr, AssignmentStmt, AssignmentExpr))
        reassigned = min(
            (
                (line, column)
                for found in relevant
                if (line := found.end_line) is not None and (column := found.end_column) is not None
                if any(rewrites(target, path) for target in (found.lvalues if isinstance(found, AssignmentStmt) else (found.target,) if isinstance(found, AssignmentExpr) else ()))
            ),
            default=None,
        )
        return any(
            (isinstance(call.callee, MemberExpr) and owner in _PATH_OWNERS and call.callee.name in _METHODS and same(call.callee.expr, path))
            or (resolved in _FUNCTIONS and bool(call.args) and same(call.args[0], path))
            for call in relevant
            if isinstance(call, CallExpr)
            if reassigned is None or (call.line, call.column) < reassigned
            for resolved in (called(call.callee),)
            for owner, _, _ in (resolved.rpartition("."),)
        )

    def guarded(found: Node) -> tuple[tuple[Node, Expression], ...]:
        match found:
            case ConditionalExpr(cond=test, if_expr=taken, else_expr=other):
                return (*((found, path) for path in paths(test, present=True) if reads((taken,), path)), *((found, path) for path in paths(test, present=False) if reads((other,), path)))
            case IfStmt(expr=tests, body=branches, else_body=other):
                return (
                    *((test, path) for test, taken in zip(tests, branches) for path in paths(test, present=True) if reads((taken,), path)),
                    *((test, path) for test in tests for path in paths(test, present=False) if other is not None and reads((other,), path)),
                )
            case _:
                return ()

    def exited(body: list[Statement]) -> tuple[tuple[Node, Expression], ...]:
        """Each `if` testing a path absent whose branch ends the scope with no `else`, and whose later siblings operate on the path."""
        return tuple(
            (statement, path)
            for index, statement in enumerate(body)
            if isinstance(statement, IfStmt) and statement.else_body is None and isinstance(next(reversed(statement.body[0].body), None), ReturnStmt | RaiseStmt | ContinueStmt | BreakStmt)
            for path in paths(statement.expr[0], present=False)
            if reads(tuple(body[index + 1 :]), path)
        )

    errors.extend((
        *(
            ErrorStatementForm.from_node(
                found,
                f"`try` around `{spelled(node, written)}` discards the error a rejected value raises, validate values at construction or return the caught error as a typed failure holding it as cause",
            )
            for found, written in chain.from_iterable(map(caught, nodes))
        ),
        *(
            ErrorStatementForm.from_node(
                found,
                f"`{spelled(node, found)}` builds a selection or iteration and discards it, return or bind the value it builds, or run the per-item effect inside the expression whose result the caller receives (`catch(...)(tuple)`, `anyio` gather)",
            )
            for found in chain.from_iterable(map(discarding, nodes))
        ),
        *(
            ErrorStatementForm.from_node(
                found, f"Existence test on `{spelled(node, path)}` races the operation it guards, delete the test and run the operation as `catch(<callee>, exception=OSError)(<arguments>)`"
            )
            for found, path in dict.fromkeys(
                chain(chain.from_iterable(map(guarded, nodes)), chain.from_iterable(map(exited, (node.defs, *(found.body for found in nodes if isinstance(found, Block))))))
            )
        ),
    ))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorStatementForm", "check")
