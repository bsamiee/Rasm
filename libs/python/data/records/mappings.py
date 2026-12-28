"""Mappings built from rows of keys and values."""

from collections import defaultdict
from collections.abc import Hashable, Iterable

# --- [OPERATIONS] -----------------------------------------------------------------------


def grouped[K: Hashable, V](rows: Iterable[tuple[K, V]], /) -> dict[K, tuple[V, ...]]:
    """Returns the values of each key, keys and values in the order the rows first show them."""
    held: defaultdict[K, list[V]] = defaultdict(list)
    for key, value in rows:
        held[key].append(value)
    return {key: tuple(values) for key, values in held.items()}


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["grouped"]
