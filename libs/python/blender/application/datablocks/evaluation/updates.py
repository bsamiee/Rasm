"""Durable ID changes and native dependency-graph filtering."""

from collections.abc import Callable
from enum import auto, Flag
from functools import reduce
from typing import Self

import bpy
from expression import NOTHING, Ok, Option, option
import msgspec

from rasm.datablocks.ids.references import IdReference
from rasm.records.faults import Outcome

# --- [TYPES] ----------------------------------------------------------------------------


class UpdateKind(Flag):
    """Change kinds depsgraph update reports, in the order of the update flags reading them."""

    GEOMETRY = auto()
    TRANSFORM = auto()
    SHADING = auto()

    @classmethod
    def of(cls, update: bpy.types.DepsgraphUpdate, /) -> Self:
        """Reads the change kinds an update reports during its handler call, `UpdateKind(0)` for none."""
        flags = (update.is_updated_geometry, update.is_updated_transform, update.is_updated_shading)
        return reduce(cls.__or__, (kind for kind, flagged in zip(cls, flags) if flagged), cls(0))


class IdUpdate(msgspec.Struct, frozen=True, kw_only=True):
    """Original ID changes kept past handler call."""

    reference: IdReference[bpy.types.ID]
    changes: UpdateKind

    @classmethod
    def of(cls, item: bpy.types.DepsgraphUpdate) -> Option[Self]:
        """Copies native update during handler call, Nothing for an update naming no ID."""
        return option.of_optional(item.id).map(lambda block: cls(reference=IdReference.of(block), changes=UpdateKind.of(item)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def when_updated(
    ids: tuple[type[bpy.types.ID], ...], body: Callable[[bpy.types.Scene, tuple[bpy.types.DepsgraphUpdate, ...]], Outcome[None]], /, *, changes: Option[UpdateKind] = NOTHING
) -> Callable[[bpy.types.Scene, bpy.types.Depsgraph], Outcome[None]]:
    """Returns a depsgraph handler body running `body` with the updates to these ID types, of any kind unless `changes` names some, and doing nothing when none matches."""

    def handled(scene: bpy.types.Scene, depsgraph: bpy.types.Depsgraph, /) -> Outcome[None]:
        updates = tuple(item for item in depsgraph.updates if isinstance(item.id, ids) and changes.map(lambda kinds: bool(UpdateKind.of(item) & kinds)).default_value(value=True))
        return body(scene, updates) if updates else Ok(None)

    return handled


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["IdUpdate", "UpdateKind", "when_updated"]
