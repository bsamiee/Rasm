"""Tasks side by side: steps started together, with their results in the order they were given."""

from collections.abc import Coroutine

import anyio

# --- [OPERATIONS] -----------------------------------------------------------------------


async def gathered[T](*steps: Coroutine[object, object, T]) -> tuple[T, ...]:
    """Runs steps side by side and returns their results in order."""
    async with anyio.create_task_group() as group:
        running = tuple(map(group.create_task, steps))
    return tuple(task.return_value for task in running)


async def both[A, B](one: Coroutine[object, object, A], other: Coroutine[object, object, B], /) -> tuple[A, B]:
    """Runs two steps of different results side by side."""
    async with anyio.create_task_group() as group:
        first, second = group.create_task(one), group.create_task(other)
    return first.return_value, second.return_value


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["both", "gathered"]
