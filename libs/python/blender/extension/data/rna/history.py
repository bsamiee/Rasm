"""Dated histories with bounded retention and acronym-preserving identifier word splitting."""

import datetime
import re
from typing import Annotated, Final, Self

from expression import NOTHING, Option, Some
import msgspec

# --- [CONSTANTS] ------------------------------------------------------------------------

_WORDS: Final = re.compile(r"[A-Z]+(?![a-z])|[A-Z]?[a-z]+|[0-9]+")

# --- [MODELS] ---------------------------------------------------------------------------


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
        return type(self)(past=past[: retention.capacity])

    def at(self, offset: int) -> Option[Dated[T]]:
        """Returns the entry at a signed one-based offset, past for positive and future for negative, `NOTHING` at zero or past either end."""
        source, distance = self.past if offset > 0 else self.future, abs(offset)
        return Some(source[distance - 1]) if 0 < distance <= len(source) else NOTHING

    def step(self, offset: int, current: Dated[T], retention: Retention) -> Option[tuple[T, Self, Self]]:
        """Returns the value at a signed one-based offset, the history arriving there, and the history a refused write keeps, both holding current."""
        order, distance = 1 if offset > 0 else -1, abs(offset)
        source, other = (self.past, self.future)[::order]
        (arrived_past, arrived_future), (kept_past, kept_future) = (
            (near, far[: retention.capacity])[::order] for near, far in ((source[distance:], (*reversed(source[: distance - 1]), current, *other)), (source, (current, *other)))
        )
        return self.at(offset).map(
            lambda entry: (entry.value, msgspec.structs.replace(self, past=arrived_past, future=arrived_future), msgspec.structs.replace(self, past=kept_past, future=kept_future))
        )

    def remove(self, value: T) -> Self:
        """Removes the entries holding value."""
        return type(self)(past=tuple(entry for entry in self.past if entry.value != value), future=tuple(entry for entry in self.future if entry.value != value))


# --- [OPERATIONS] -----------------------------------------------------------------------


def words(name: str, /) -> tuple[str, ...]:
    """Returns the words a name spells, each case change, digit run, and separator a boundary, an acronym run kept whole (`HDRTone` as `HDR`, `Tone`)."""
    return tuple(match.group() for match in _WORDS.finditer(name))


def label(name: str, /) -> str:
    """Returns a name formatted as title-cased words with acronym runs kept whole (`HDRTone` as `HDR Tone`, `camera_display` as `Camera Display`)."""
    return " ".join(word if word.isupper() else word.capitalize() for word in words(name))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Dated", "History", "Retention", "label", "words"]
