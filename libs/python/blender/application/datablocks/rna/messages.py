"""Native Blender message-bus publication for RNA setting changes."""

import bpy

from rasm.datablocks.rna.descriptors import Descriptor
from rasm.datablocks.rna.paths import definition_at, rna_definition, Struct

type MessageKey = bpy.types.Property | bpy.types.Struct | type[Struct] | tuple[bpy.types.Struct | type[Struct], str]


def publish_rna(key: MessageKey | Descriptor, /) -> None:
    """Publishes a RNA message-bus notification for a descriptor or typed RNA key."""
    target: bpy.types.Property | bpy.types.Struct | tuple[bpy.types.Struct, str]
    match key:
        case Descriptor():
            owner = definition_at(rna_definition(key.root), key.owner).default_with(lambda: rna_definition(key.root))
            target = (owner, key.prop.identifier)
        case owner, str(name):
            target = (owner if isinstance(owner, bpy.types.Struct) else rna_definition(owner), name)
        case type() as struct_type:
            target = rna_definition(struct_type)
        case bpy.types.Property() | bpy.types.Struct() as struct_or_prop:
            target = struct_or_prop
    bpy.msgbus.publish_rna(key=target)


__all__ = ["MessageKey", "publish_rna"]
