"""Least-recently-used values owned by one review session."""

from collections import OrderedDict
from collections.abc import Hashable

from expression import Option, option

# --- [MODELS] ---------------------------------------------------------------------------


class Retained[K: Hashable, V]:
    """Keeps a bounded number of values in access order."""

    __slots__ = ("capacity", "entries")

    def __init__(self, capacity: int, /) -> None:
        self.capacity = capacity
        self.entries: OrderedDict[K, V] = OrderedDict()

    def get(self, key: K, /) -> Option[V]:
        """Returns a cached value and marks it as recently used."""

        def touched(value: V) -> V:
            self.entries.move_to_end(key)
            return value

        return option.of_optional(self.entries.get(key)).map(touched)

    def put(self, key: K, value: V, /) -> V:
        """Stores a value and releases the oldest entry when full."""
        self.entries[key] = value
        self.entries.move_to_end(key)
        match len(self.entries) > self.capacity:
            case True:
                self.entries.popitem(last=False)
            case False:
                pass
        return value


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Retained"]
