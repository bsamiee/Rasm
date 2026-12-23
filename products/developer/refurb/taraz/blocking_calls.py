"""Blocking calls a coroutine evaluates in its own frame."""

from collections.abc import Iterable
import socket
import tempfile
from typing import override, Self

from mypy.nodes import AwaitExpr, CallExpr, FuncDef

from refurb_taraz.edits import Edit
from refurb_taraz.modules import Module
from refurb_taraz.rules import Rule
from refurb_taraz.symbols import fullname
from refurb_taraz.traversal import evaluated, iteration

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
        owners = {call: owner for owner, call in file.calls(_BLOCKING)}
        frames = (
            *((function.body,) for function in file.nodes(FuncDef) if function.is_coroutine),
            *(held for generator in file.generators for held in (iteration(generator),) if any(generator.is_async) or any(evaluated(part, AwaitExpr) for part in held)),
        )
        module = file.spelling("anyio")
        return (
            cls.at(
                call,
                f"`{file.line(call)}` blocks the event loop inside a coroutine, await `anyio.{name}`",
                () if module is None else (Edit.of(call, f"await {module}.{name}{file.text(call).removeprefix(file.text(call.callee))}"),),
            )
            for frame in (frames if owners else ())
            for part in frame
            for call in evaluated(part, CallExpr)
            if call in owners
            for name in (owners[call].rpartition(".")[2],)
        )
