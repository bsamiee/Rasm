"""Effect phases, exclusive ranks, and stage boundaries."""

from collections.abc import Sequence
from typing import final

from expression import Error, Ok
import msgspec

from rasm.compositing.effects.installation import CompositorEffect
from rasm.records.faults import Fault, Outcome, Reason
from rasm.records.fields import Identifier

# --- [TYPES] ----------------------------------------------------------------------------


@final
class Phase(msgspec.Struct, frozen=True, kw_only=True):
    """Run of ranked effects in processing order under its key, each member one rank, the add menu filing them under the key's display name."""

    key: Identifier
    members: tuple[CompositorEffect | tuple[CompositorEffect, ...], ...]

    @property
    def ranked(self) -> tuple[tuple[CompositorEffect, ...], ...]:
        """Effects of each rank in order."""
        return tuple(member if isinstance(member, tuple) else (member,) for member in self.members)


class StageBorder(msgspec.Struct, frozen=True, kw_only=True):
    """Ordering invariant refusing drops or moves that place any trailing effect before any leading effect."""

    leading: frozenset[Identifier]
    trailing: frozenset[Identifier]
    description: str = ""

    def crosses(self, order: Sequence[Identifier]) -> bool:
        """Returns whether any trailing key precedes any leading key in `order`."""
        lead_max = max((index for index, key in enumerate(order) if key in self.leading), default=-1)
        trail_min = min((index for index, key in enumerate(order) if key in self.trailing), default=len(order))
        return trail_min < lead_max

    def check(self, order: Sequence[Identifier], subject: object) -> Outcome[None]:
        """Refuses `order` when a trailing effect crosses ahead of a leading effect."""
        return Error(Fault.of(Reason.OUTSIDE, subject, tuple(order), member=self.description or "stage border")) if self.crosses(order) else Ok(None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Phase", "StageBorder"]
