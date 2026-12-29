"""Blocking calls a coroutine evaluates in its own frame."""

from collections.abc import Iterable
import socket
import tempfile
from typing import override, Self

from mypy.nodes import AwaitExpr, CallExpr, ClassDef, FuncDef, IndexExpr, MemberExpr

from refurb_taraz.edits import Edit
from refurb_taraz.modules import Module
from refurb_taraz.rules import Rule
from refurb_taraz.symbols import fullname
from refurb_taraz.traversal import in_frame, iteration, walked

# --- [VALUES] ---------------------------------------------------------------------------

_BLOCKING = frozenset(map(fullname, (socket.getnameinfo, tempfile.gettempdir, tempfile.gettempdirb, tempfile.mkdtemp, tempfile.mkstemp)))

# --- [ENTRY_POINTS] ---------------------------------------------------------------------


class ErrorBlockingCall(Rule):
    """Blocking call inside a coroutine, which stops every other task of the event loop until it returns.

    Nested function, lambda, and synchronous generator bodies run outside the coroutine's frame, and an asynchronous generator evaluates in the event loop as its own frame.

    Bad:

    ```
    async def staged() -> str:
        return tempfile.mkdtemp()
    ```

    Good:

    ```
    async def staged() -> str:
        return await anyio.mkdtemp()
    ```
    """

    code = 119
    categories = ("function",)

    @override
    @classmethod
    def found(cls, file: Module, /) -> Iterable[Self]:
        """Reports calls in a coroutine's body, the class bodies, decorators, and defaults it evaluates, and the first iterable of each generator inside it."""
        if not (owners := {call: owner.rpartition(".")[2] for owner, call in file.calls(_BLOCKING)}):
            return ()
        frames = (
            *((function.body,) for function in file.nodes(FuncDef) if function.is_coroutine),
            *(held for generator in file.generators for held in (iteration(generator),) if any(generator.is_async) or walked(held, AwaitExpr, children=in_frame)),
        )
        module = file.spelling("anyio")
        grouped = (
            frozenset((
                *walked((owner.defs for owner in file.nodes(ClassDef)), CallExpr, children=in_frame),
                *(node.expr for node in file.nodes(MemberExpr, AwaitExpr)),
                *(index.base for index in file.nodes(IndexExpr)),
                *(call.callee for call in file.nodes(CallExpr)),
            ))
            if module is not None
            else ()
        )
        return (
            cls.at(
                call,
                f"`{file.line(call)}` blocks the event loop inside a coroutine, await `anyio.{name}`",
                (Edit.of(call, f"await {file.called(call, f'{module}.{name}')}"),) if module is not None and call not in grouped else (),
            )
            for frame in frames
            for call in walked(frame, CallExpr, children=in_frame)
            if (name := owners.get(call)) is not None
        )
