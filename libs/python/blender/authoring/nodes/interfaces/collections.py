"""Match occurrences and order native item collections."""

from collections import defaultdict, deque
from collections.abc import Callable, Hashable, Iterable
from itertools import starmap

from expression.collections import seq

# --- [OPERATIONS] -----------------------------------------------------------------------


def matched_items[K: Hashable, T](live: Iterable[tuple[K, T]], requests: Iterable[K], /) -> tuple[T | None, ...]:
    """Matches each request to the next live item with that key in native order."""
    available: defaultdict[K, deque[T]] = defaultdict(deque)
    seq.iter(lambda pair: available[pair[0]].append(pair[1]))(live)
    return tuple(candidates.popleft() if (candidates := available.get(request)) is not None and candidates else None for request in requests)


def ordered_items[K](live: Iterable[K], desired: Iterable[K], moved: Callable[[int, int], None]) -> None:
    """Moves native items into desired identifier order, retaining every item and its identifier."""
    current = list(live)

    def move(change: tuple[int, int], /) -> None:
        position, index = change
        moved(position, index)
        current.insert(index, current.pop(position))

    seq.iter(move)((current.index(identifier), index) for index, identifier in enumerate(desired) if current[index] != identifier)


def reconciled_items[T](size: int, matched: tuple[int | None, ...], removed: Callable[[int], None], placed: Callable[[int, int | None], T], moved: Callable[[int, int], None], /) -> tuple[T, ...]:
    """Removes unmatched native items, appends new items, then orders retained and appended items without replacing their native sockets."""
    kept = frozenset(index for index in matched if index is not None)
    desired = tuple(~index if held is None else held for index, held in enumerate(matched))
    seq.iter(removed)(index for index in reversed(range(size)) if index not in kept)
    rows = tuple(starmap(placed, enumerate(matched)))
    ordered_items((*sorted(kept), *(index for index in desired if index < 0)), desired, moved)
    return rows


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ordered_items"]
