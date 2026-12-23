"""Native Blender message-bus publication for RNA setting changes."""

import bpy

from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import definition_at, rna_definition, Struct

# --- [TYPES] ----------------------------------------------------------------------------

type MessageKey = bpy.types.Property | bpy.types.Struct | type[Struct] | tuple[bpy.types.Struct | type[Struct], str] | Descriptor

# --- [OPERATIONS] -----------------------------------------------------------------------


def publish_rna(key: MessageKey, /) -> None:
    """Notify subscribers to the registered RNA class or one of its properties."""
    match key:
        case Descriptor(root=root, owner=path, prop=prop):
            owner = definition_at(rna_definition(root), path).to_optional()
            if owner is None:
                raise LookupError(key.member)
            bpy.msgbus.publish_rna(key=(getattr(bpy.types, owner.identifier), prop.identifier))
        case source, name:
            schema = source if isinstance(source, bpy.types.Struct) else rna_definition(source)
            bpy.msgbus.publish_rna(key=(getattr(bpy.types, schema.identifier, source), name))
        case bpy.types.Property() as prop:
            bpy.msgbus.publish_rna(key=prop)
        case source:
            schema = source if isinstance(source, bpy.types.Struct) else rna_definition(source)
            bpy.msgbus.publish_rna(key=getattr(bpy.types, schema.identifier, source))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["MessageKey", "publish_rna"]
