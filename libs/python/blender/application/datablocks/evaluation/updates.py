"""What Blender reports as changed: data-blocks an evaluation updated, and settings on its message bus."""

from collections.abc import Callable
from enum import auto, Flag
from functools import partial, reduce
from typing import Literal, Self

import bpy
from expression import Ok, Option, option
import msgspec

from rasm.datablocks.ids.references import IdReference
from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct, definition_at, rna_definition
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


type MessageKey = bpy.types.bpy_prop | bpy.types.Struct | type[BpyStruct] | tuple[bpy.types.Struct | type[BpyStruct], str] | Descriptor

# --- [OPERATIONS] -----------------------------------------------------------------------


def when_updated(
    ids: tuple[type[bpy.types.ID], ...], body: Callable[[bpy.types.Scene, tuple[bpy.types.DepsgraphUpdate, ...]], Outcome[None]], /, *, changes: UpdateKind | None = None
) -> Callable[[bpy.types.Scene, bpy.types.Depsgraph], Outcome[None]]:
    """Returns a depsgraph handler body running `body` with the updates to these ID types, of any kind unless `changes` names some, and doing nothing when none matches."""

    def handled(scene: bpy.types.Scene, depsgraph: bpy.types.Depsgraph, /) -> Outcome[None]:
        updates = tuple(item for item in depsgraph.updates if isinstance(item.id, ids) and (changes is None or UpdateKind.of(item) & changes))
        return body(scene, updates) if updates else Ok(None)

    return handled


def publish_rna(key: MessageKey, /) -> None:
    """Notifies subscribers to a registered RNA class, one of its members, or one struct's live property."""
    _sent(key, partial(bpy.msgbus.publish_rna))


def subscribe_rna(key: MessageKey, owner: object, notify: Callable[[], None], /, *, persistent: bool = False) -> None:
    """Calls the function `notify` after changes to the keyed class or property until `bpy.msgbus.clear_by_owner(owner)` or a file load."""
    options: set[Literal["PERSISTENT"]] = {"PERSISTENT"} if persistent else set()
    _sent(key, partial(bpy.msgbus.subscribe_rna, owner=owner, args=(), notify=notify, options=options))


def _sent(key: MessageKey, send: partial[None], /) -> None:
    """Keys each definition by its own class, as two extensions can register property groups under one identifier."""

    def held(source: object, /) -> type[BpyStruct]:
        return type((source if isinstance(source, bpy.types.Struct) else rna_definition(source)).type_recast())

    match key:
        case bpy.types.bpy_prop():
            send(key=key)
        case Descriptor(root=root, owner=path, prop=prop):
            owner = definition_at(root, path).to_optional()
            if owner is None:
                raise LookupError(key.member)
            send(key=(held(owner), prop.identifier))
        case source, name:
            send(key=(held(source), name))
        case source:
            send(key=held(source))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["IdUpdate", "MessageKey", "UpdateKind", "publish_rna", "subscribe_rna", "when_updated"]
