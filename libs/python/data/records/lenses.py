"""Lenses reading and changing one value deep inside an immutable record."""

from collections.abc import Callable
from functools import reduce
from itertools import accumulate
from types import MemberDescriptorType

from expression import NOTHING, Option, Some
import msgspec

# --- [TYPES] ----------------------------------------------------------------------------


class Lens(tuple[object, ...]):
    """Path from a record to one value it holds, each step a struct member read from its class (`Scene.items`) or a 0-based tuple index."""

    __slots__ = ()

    def get[V](self, kind: type[V], record: object, /) -> Option[V]:
        """Returns the `kind` value at the path, `NOTHING` where a step or the value's class misses."""
        match reduce(_selected, self, Some(record)):
            case Some(found) if isinstance(found, kind):
                return Some(found)
            case _:
                return NOTHING

    def modify[T: msgspec.Struct, V](self, kind: type[V], record: T, change: Callable[[V], object], /) -> Option[T]:
        """Returns record with the `kind` value at the path changed, every struct and tuple around it rebuilt, `NOTHING` where a step or the value's class misses."""
        initial: Option[object] = Some(record)
        path = tuple(accumulate(self, _selected, initial=initial))
        match path[-1]:
            case Some(found) if isinstance(found, kind):
                rebuilt = reduce(_replaced, zip(reversed(path[:-1]), reversed(self), strict=True), change(found))
                return Some(rebuilt) if isinstance(rebuilt, type(record)) else NOTHING
            case _:
                return NOTHING


# --- [OPERATIONS] -----------------------------------------------------------------------


def _selected(held: Option[object], step: object) -> Option[object]:
    match held, step:
        case Some(msgspec.Struct() as owner), MemberDescriptorType() as field if isinstance(owner, field.__objclass__):
            return Some(field.__get__(owner))
        case Some(tuple(items)), int(index) if 0 <= index < len(items):
            return Some(items[index])
        case _:
            return NOTHING


def _replaced(value: object, slot: tuple[Option[object], object], /) -> object:
    match slot:
        case Some(msgspec.Struct() as owner), MemberDescriptorType() as field:
            return msgspec.structs.replace(owner, **{field.__name__: value})
        case Some(tuple(items)), int(index):
            return (*items[:index], value, *items[index + 1 :])
        case _:
            raise TypeError(slot)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Lens"]
