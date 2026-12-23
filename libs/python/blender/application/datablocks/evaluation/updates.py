"""Durable ID changes and native dependency-graph filtering."""

from collections.abc import Callable
from enum import auto, Flag
from functools import reduce
from typing import Self

import bpy
from expression import NOTHING, Ok, Option, option
import msgspec

from rasm.datablocks.ids.references import Handle
from rasm.records.faults import Outcome

# --- [TYPES] ----------------------------------------------------------------------------


class Change(Flag):
    """Change kinds depsgraph update reports, in the order of the update flags reading them."""

    GEOMETRY = auto()
    TRANSFORM = auto()
    SHADING = auto()

    @classmethod
    def of(cls, update: bpy.types.DepsgraphUpdate, /) -> Self:
        """Reads the change kinds an update reports during its handler call, `Change(0)` for none."""
        flags = (update.is_updated_geometry, update.is_updated_transform, update.is_updated_shading)
        return reduce(cls.__or__, (kind for kind, flagged in zip(cls, flags) if flagged), cls(0))


class Update(msgspec.Struct, frozen=True, kw_only=True):
    """Original ID changes kept past handler call."""

    handle: Handle[bpy.types.ID]
    changes: Change

    @classmethod
    def of(cls, item: bpy.types.DepsgraphUpdate) -> Option[Self]:
        """Copies native update during handler call, Nothing for an update naming no ID."""
        return option.of_optional(item.id).map(lambda block: cls(handle=Handle.of(block), changes=Change.of(item)))


# --- [OPERATIONS] -----------------------------------------------------------------------


def updated(
    ids: tuple[type[bpy.types.ID], ...],
    body: Callable[[bpy.types.Scene, tuple[bpy.types.DepsgraphUpdate, ...]], Outcome[None]],
    scene: bpy.types.Scene,
    depsgraph: bpy.types.Depsgraph,
    /,
    *,
    changes: Option[Change] = NOTHING,
) -> Outcome[None]:
    """Passes the scene and depsgraph updates of ID types reporting a change kind (any for Nothing) to body, Ok(None) when none matches."""
    updates = tuple(item for item in depsgraph.updates if isinstance(item.id, ids) and changes.map(lambda kinds: bool(Change.of(item) & kinds)).default_value(value=True))
    return body(scene, updates) if updates else Ok(None)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Change", "Update", "updated"]
