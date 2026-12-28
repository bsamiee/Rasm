"""Native Blender message-bus publication and subscription for RNA setting changes."""

from collections.abc import Callable
from functools import partial
from typing import Literal

import bpy

from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.structs import BpyStruct, definition_at, rna_definition

# --- [TYPES] ----------------------------------------------------------------------------

type MessageKey = bpy.types.bpy_prop | bpy.types.Struct | type[BpyStruct] | tuple[bpy.types.Struct | type[BpyStruct], str] | Descriptor

# --- [OPERATIONS] -----------------------------------------------------------------------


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
            owner = definition_at(rna_definition(root), path).to_optional()
            if owner is None:
                raise LookupError(key.member)
            send(key=(held(owner), prop.identifier))
        case source, name:
            send(key=(held(source), name))
        case source:
            send(key=held(source))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MessageKey", "publish_rna", "subscribe_rna"]
