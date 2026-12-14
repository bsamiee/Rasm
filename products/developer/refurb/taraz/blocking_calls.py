"""Blocking calls a coroutine evaluates in its own frame."""

from collections.abc import Iterable
from itertools import chain
import socket
import tempfile
from typing import override, Self

from mypy.nodes import AwaitExpr, CallExpr, FuncDef, GeneratorExpr, Node

from .edits import Edit
from .rules import File, Rule
from .symbols import fullname
from .traversal import evaluated

# --- [CONSTANTS] ------------------------------------------------------------------------

_BLOCKING = frozenset(map(fullname, (socket.getnameinfo, tempfile.gettempdir, tempfile.gettempdirb, tempfile.mkdtemp, tempfile.mkstemp)))

# --- [ERRORS] ---------------------------------------------------------------------------


class ErrorBlockingCall(Rule):
    """Blocking call inside a coroutine, which stops every other task of the event loop until it returns.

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
    def found(cls, file: File, /) -> Iterable[Self]:
        """Reports calls in a coroutine's body, the class bodies, decorators, and defaults it evaluates, and the first iterable of each generator inside it.

        Nested function, lambda, and synchronous generator bodies run outside the frame, and an asynchronous generator evaluates in the event loop as its own frame.
        """

        def parts(generator: GeneratorExpr) -> tuple[Node, ...]:
            return (generator.left_expr, *generator.sequences[1:], *chain.from_iterable(generator.condlists))

        owners = {call: owner for owner, call in file.calls(_BLOCKING)}
        frames = (
            *((function.body,) for function in file.nodes(FuncDef) if function.is_coroutine),
            *(held for generator in file.generators for held in (parts(generator),) if any(generator.is_async) or any(evaluated(part, AwaitExpr) for part in held)),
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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ("ErrorBlockingCall",)
