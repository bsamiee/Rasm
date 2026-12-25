"""Tasks side by side: steps started together, with their results in the order they were given."""

from collections.abc import Coroutine

import anyio

# --- [OPERATIONS] -----------------------------------------------------------------------


async def gathered[T](*steps: Coroutine[object, object, T]) -> tuple[T, ...]:
    """Runs steps side by side and returns their results in order."""
    results = dict[int, T]()

    async def held(at: int, step: Coroutine[object, object, T], /) -> None:
        results[at] = await step

    async with anyio.create_task_group() as group:
        for at, step in enumerate(steps):
            group.start_soon(held, at, step)
    return tuple(results[at] for at in range(len(steps)))


async def both[A, B](one: Coroutine[object, object, A], other: Coroutine[object, object, B], /) -> tuple[A, B]:
    """Runs two steps of different results side by side."""
    first, second = list[A](), list[B]()

    async def held[T](into: list[T], step: Coroutine[object, object, T], /) -> None:
        into.append(await step)

    async with anyio.create_task_group() as group:
        group.start_soon(held, first, one)
        group.start_soon(held, second, other)
    return first[0], second[0]


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["both", "gathered"]
