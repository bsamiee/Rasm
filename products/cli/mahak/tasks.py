"""Tasks side by side: steps started together, with their results in the order they were given."""

from collections.abc import Coroutine

import anyio

# --- [OPERATIONS] -----------------------------------------------------------------------


async def gathered[T](*steps: Coroutine[object, object, T]) -> tuple[T, ...]:
    """Runs steps side by side and returns their results in order."""
    tasks: list[anyio.TaskHandle[T]] = []
    async with anyio.create_task_group() as group:
        tasks.extend(group.create_task(step) for step in steps)
    return tuple(task.return_value for task in tasks)


# --- [EXPORTS] --------------------------------------------------------------------------


__all__ = ()
