"""Tasks side by side: one step started for every item at once, their results in the order of the items, as `anyio.amap` gives them from a release newer than the one Blender's packages allow."""

from collections.abc import Awaitable, Callable, Iterable

import anyio

# --- [OPERATIONS] -----------------------------------------------------------------------


async def amap[T, R](step: Callable[[T], Awaitable[R]], items: Iterable[T], /) -> tuple[R, ...]:
    """Runs one step for each item side by side and returns their results in input order."""
    held = tuple(items)
    results = dict[int, R]()

    async def ran(at: int, item: T, /) -> None:
        results[at] = await step(item)

    async with anyio.create_task_group() as group:
        for at, item in enumerate(held):
            group.start_soon(ran, at, item)
    return tuple(results[at] for at in range(len(held)))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["amap"]
