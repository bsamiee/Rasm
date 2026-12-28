"""Undo and redo history of dated values."""

import datetime
from typing import Annotated, Self

from expression import NOTHING, Option, Some
import msgspec

# --- [TYPES] ----------------------------------------------------------------------------


class Retention(msgspec.Struct, frozen=True, kw_only=True):
    """History capacity in entries and the interval within which a new entry merges into the nearest past."""

    capacity: Annotated[int, msgspec.Meta(ge=0)] = 10
    interval: datetime.timedelta = datetime.timedelta(seconds=5)


class Dated[T](msgspec.Struct, frozen=True, kw_only=True):
    """Value with the moment it entered a history."""

    moment: Annotated[datetime.datetime, msgspec.Meta(tz=True)]
    value: T


class History[T](msgspec.Struct, frozen=True, kw_only=True):
    """Past and future entries nearest first."""

    past: tuple[Dated[T], ...] = ()
    future: tuple[Dated[T], ...] = ()

    def add(self, entry: Dated[T], retention: Retention) -> Self:
        """Adds entry as the nearest past, dropping the future and older entries of its value, or moves a differing nearest past to its moment inside the merge interval."""
        match self.past:
            case (head, *rest) if not self.future and head.value != entry.value and datetime.timedelta() <= entry.moment - head.moment < retention.interval:
                past = (msgspec.structs.replace(head, moment=entry.moment), *rest)
            case _:
                past = (entry, *(held for held in self.past if held.value != entry.value))
        return msgspec.structs.replace(self, past=past[: retention.capacity], future=())

    def at(self, offset: int) -> Option[Dated[T]]:
        """Returns the entry at a signed one-based offset, past for positive and future for negative, `NOTHING` at zero or past either end."""
        source, distance = self.past if offset > 0 else self.future, abs(offset)
        return Some(source[distance - 1]) if 0 < distance <= len(source) else NOTHING

    def step(self, offset: int, current: Dated[T], retention: Retention) -> Option[tuple[T, Self, Self]]:
        """Returns the value at a signed one-based offset, the history arriving there, and the history a refused write keeps, both holding current."""
        match self.at(offset):
            case Some(entry):
                order, distance = 1 if offset > 0 else -1, abs(offset)
                source, other = (self.past, self.future)[::order]
                histories = ((source[distance:], (*reversed(source[: distance - 1]), current, *other)), (source, (current, *other)))
                arrived, kept = (msgspec.structs.replace(self, past=past, future=future) for near, far in histories for past, future in ((near, far[: retention.capacity])[::order],))
                return Some((entry.value, arrived, kept))
            case _:
                return NOTHING

    def remove(self, value: T) -> Self:
        """Removes the entries holding value."""
        past, future = (tuple(entry for entry in entries if entry.value != value) for entries in (self.past, self.future))
        return msgspec.structs.replace(self, past=past, future=future)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Dated", "History", "Retention"]
