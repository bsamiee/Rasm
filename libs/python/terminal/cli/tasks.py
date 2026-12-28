"""Steps of a command run side by side, their results in the order they were given or the order they are reached."""

from collections.abc import AsyncGenerator, Awaitable, Callable, Coroutine, Iterable
from contextlib import asynccontextmanager
import math

import anyio
from anyio.streams.memory import MemoryObjectReceiveStream, MemoryObjectSendStream

# --- [OPERATIONS] -----------------------------------------------------------------------


async def gathered[T](*steps: Coroutine[object, object, T]) -> tuple[T, ...]:
    """Runs steps side by side and returns their results in order."""
    tasks = list[anyio.TaskHandle[T]]()
    async with anyio.create_task_group() as group:
        tasks.extend(map(group.create_task, steps))
    return tuple(task.return_value for task in tasks)


@asynccontextmanager
async def finished[T](steps: Iterable[Callable[[], Awaitable[T]]], /) -> AsyncGenerator[MemoryObjectReceiveStream[T]]:
    """Runs steps side by side and lends their results as each is reached. Leaving early cancels the rest."""
    send, receive = anyio.create_memory_object_stream[T](math.inf)

    async def run(step: Callable[[], Awaitable[T]], out: MemoryObjectSendStream[T], /) -> None:
        async with out:
            await out.send(await step())

    async with anyio.create_task_group() as group, receive:
        async with send:
            for step in steps:
                group.start_soon(run, step, send.clone())
        try:
            yield receive
        finally:
            group.cancel_scope.cancel()


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["finished", "gathered"]
