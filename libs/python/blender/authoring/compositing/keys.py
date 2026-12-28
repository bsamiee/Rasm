"""Keys that stay with an effect, a layer or a mask while its neighbors move, come and go."""

from collections.abc import Callable, Iterable
from itertools import count
from typing import Protocol

import msgspec

from rasm.records.fields import Identifier

# --- [TYPES] ----------------------------------------------------------------------------


class Keyed(Protocol):
    """Record that states its key, empty until it joins others."""

    @property
    def key(self) -> Identifier:
        """Name of the record among its neighbors."""
        ...


# --- [OPERATIONS] -----------------------------------------------------------------------


def keyed[T: Keyed](items: Iterable[T], stem: Callable[[T], Identifier], /, *, taken: frozenset[Identifier] = frozenset()) -> tuple[T, ...]:
    """Gives each item without a key the first free one, as `mask_2`.

    Returns:
        The items in order, the others under the keys they had.

    Raises:
        ValueError: Two items state one key, or an item states one of `taken`.
    """
    held = tuple(items)
    stated = tuple(item.key for item in held if item.key)
    used = {*taken, *stated}
    if len(used) < len(taken) + len(stated):
        raise ValueError(f"Two items share a key: {', '.join(stated)}")

    def fresh(name: Identifier) -> Identifier:
        key = next(key for number in count(1) if (key := f"{name}_{number}") not in used)
        used.add(key)
        return key

    return tuple(item if item.key else msgspec.structs.replace(item, key=fresh(stem(item))) for item in held)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
