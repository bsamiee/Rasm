"""Calls whose effect the caller cannot see: removal errors discarded, Blender registration of `Annotated` property declarations, and blocking calls inside a coroutine."""

from itertools import chain, starmap
import shutil
import socket
import tempfile

from mypy.nodes import AssignmentStmt, AwaitExpr, CallExpr, FuncDef, GeneratorExpr, LambdaExpr, ListComprehension, MypyFile, NameExpr, Node, RefExpr, SetComprehension, TypeInfo
from mypy.types import UnboundType

from refurb.error import Error

from ._findings import called, fullname, RasmError, spelled
from ._loops import Collected, descended

# --- [CONSTANTS] ------------------------------------------------------------------------

_REMOVAL = f"{shutil.__name__}.rmtree"
_ANNOTATED = frozenset(("typing.Annotated", "typing_extensions.Annotated"))
_BLOCKING = frozenset(map(fullname, (socket.getnameinfo, tempfile.gettempdir, tempfile.gettempdirb, tempfile.mkdtemp, tempfile.mkstemp)))

# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorMisusedCall(RasmError):
    """Call hiding its effect from the caller: `shutil.rmtree` discarding every removal failure, Blender registering a class whose properties `Annotated` declares, or a blocking call inside a coroutine.

    Bad:

    ```
    shutil.rmtree(folder, ignore_errors=True)


    async def staged() -> str:
        return tempfile.mkdtemp()
    ```

    Good:

    ```
    catch(shutil.rmtree, exception=OSError)(folder)


    async def staged() -> str:
        return await anyio.to_thread.run_sync(tempfile.mkdtemp)
    ```
    """

    code = 110
    categories = ("function",)


# --- [COMPOSITION] ----------------------------------------------------------------------


def check(node: MypyFile, errors: list[Error]) -> None:
    """Reports each `shutil.rmtree` passing `ignore_errors=True`, each `bpy.utils.register_class` of a class of the module annotating a field with `Annotated`, and each blocking call a coroutine evaluates in its own frame.

    A coroutine's frame holds its body, the class bodies, decorators, and defaults it evaluates, and the first iterable of each generator inside it, and leaves out nested function, lambda, and synchronous generator bodies; an asynchronous generator evaluates in the event loop as its own frame.
    """
    nodes = Collected(node, (CallExpr, FuncDef, LambdaExpr, GeneratorExpr, ListComprehension, SetComprehension)).nodes
    inlined = frozenset(found.generator for found in nodes if isinstance(found, ListComprehension | SetComprehension))

    def parts(scope: Node) -> tuple[Node, ...]:
        """Parts a scope evaluates in its own frame: a function or lambda body, or a generator past its first iterable."""
        match scope:
            case FuncDef(body=body) | LambdaExpr(body=body):
                return (body,)
            case GeneratorExpr(left_expr=left, sequences=[_, *later], condlists=conditions) if scope not in inlined:
                return (left, *later, *chain.from_iterable(conditions))
            case _:
                return ()

    def direct[N: Node](scope: Node, kind: type[N]) -> tuple[N, ...]:
        """Nodes of a kind a scope evaluates in its own frame, less those inside a nested scope's frame."""
        found = tuple(chain.from_iterable(Collected(part, (kind, FuncDef, LambdaExpr, GeneratorExpr)).nodes for part in parts(scope)))
        nested = frozenset(chain.from_iterable(Collected(part, (kind,)).nodes for inner in found for part in parts(inner)))
        return tuple(item for item in found if isinstance(item, kind) and item not in nested)

    def annotated(declaration: TypeInfo) -> bool:
        """Whether a class of this module annotates a field with `typing.Annotated` anywhere in its declared type."""
        return declaration.module_name == node.fullname and any(
            isinstance(part, UnboundType) and ((head := part.name.partition(".")[0]) in node.names and f"{node.names[head].fullname}{part.name.removeprefix(head)}" in _ANNOTATED)
            for statement in declaration.defn.defs.body
            if isinstance(statement, AssignmentStmt) and statement.unanalyzed_type is not None
            for part in descended((statement.unanalyzed_type,), lambda part: part.args if isinstance(part, UnboundType) else ())
        )

    def misused(found: Node) -> tuple[tuple[Node, str], ...]:
        match found:
            case CallExpr(callee=callee, arg_names=names, args=arguments, arg_kinds=kinds) if called(callee) == _REMOVAL and any(
                (name == "ignore_errors" or (index == 1 and all(kind.is_positional() for kind in kinds[:2]))) and isinstance(value, NameExpr) and value.fullname == "builtins.True"
                for index, (name, value) in enumerate(zip(names, arguments))
            ):
                return (
                    (
                        found,
                        f"`{spelled(node, callee)}` with `ignore_errors=True` discards every removal failure, call `catch(shutil.rmtree, exception=OSError)` and recover `FileNotFoundError` alone",
                    ),
                )
            case CallExpr(callee=callee, args=[RefExpr(node=TypeInfo() as declaration) as registered, *_]) if called(callee) == "bpy.utils.register_class" and annotated(declaration):
                return (
                    (
                        found,
                        f"`{spelled(node, callee)}({spelled(node, registered)})` registers `Annotated` property declarations, which Blender skips without an error, annotate each property with its `bpy.props` call, as Blender reads `__annotations__` values as property definitions",
                    ),
                )
            case _:
                return ()

    coroutines = tuple(
        scope
        for scope in nodes
        if (isinstance(scope, FuncDef) and scope.is_coroutine) or (isinstance(scope, GeneratorExpr) and scope not in inlined and (any(scope.is_async) or bool(direct(scope, AwaitExpr))))
    )
    errors.extend((
        *starmap(ErrorMisusedCall.from_node, chain.from_iterable(map(misused, nodes))),
        *(
            ErrorMisusedCall.from_node(found, f"`{spelled(node, found)}` blocks the event loop inside a coroutine, call `await anyio.<name>(<arguments>)`")
            for scope in coroutines
            for found in direct(scope, CallExpr)
            if called(found.callee) in _BLOCKING
        ),
    ))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorMisusedCall", "check")
