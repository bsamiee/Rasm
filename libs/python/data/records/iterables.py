"""Rows grouped by key, and everything reachable from a start."""

from collections import defaultdict
from collections.abc import Callable, Hashable, Iterable, Iterator
from itertools import filterfalse

from expression.collections import Block

# --- [OPERATIONS] -----------------------------------------------------------------------


def grouped[K: Hashable, V](rows: Iterable[tuple[K, V]], /) -> dict[K, tuple[V, ...]]:
    """Returns the values of each key, keys and values in the order the rows first show them."""
    held: defaultdict[K, list[V]] = defaultdict(list)
    for key, value in rows:
        held[key].append(value)
    return {key: tuple(values) for key, values in held.items()}


def reachable[T: Hashable | type](seeds: Iterable[T], children: Callable[[T], Iterable[T]], /, *, postorder: bool = False) -> Block[T]:
    """Visits each node once in depth-first child order, emitting it on discovery or, in postorder, after its descendants. Edges to visited nodes are skipped."""

    def walked() -> Iterator[T]:
        seen = set[T]()
        ancestors = list[T]()
        pending = [filterfalse(seen.__contains__, seeds)]
        while pending:
            for node in pending[-1]:
                seen.add(node)
                pending.append(filterfalse(seen.__contains__, children(node)))
                if postorder:
                    ancestors.append(node)
                else:
                    yield node
                break
            else:
                pending.pop()
                if ancestors:
                    yield ancestors.pop()

    return Block(walked())


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["grouped", "reachable"]
