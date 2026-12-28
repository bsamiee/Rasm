"""Registration and persistence of nested property groups."""

from typing import Annotated

import bpy

from rasm.addons.settings.attachments import attached_property
from rasm.blender_host.addons import Registered
from rasm.blender_host.plugin import BlendFile
from rasm.datablocks.rna.structs import PropertyCollection
from rasm.testing.outcomes import settled

# --- [FIXTURES] -------------------------------------------------------------------------


class Entry(bpy.types.PropertyGroup):
    """A weight stored as a collection item or pointer target."""

    weight: Annotated[float, bpy.props.FloatProperty(default=2.5)]


class CollectionSettings(bpy.types.PropertyGroup):
    """A collection and an independent pointer sharing one entry type."""

    entries: Annotated[PropertyCollection[Entry], bpy.props.CollectionProperty(type=Entry)]
    active: Annotated[Entry, bpy.props.PointerProperty(type=Entry)]


# --- [TESTS] ----------------------------------------------------------------------------


def test_registration_acquires_both_nested_native_property_group_types(registered: Registered, scene: bpy.types.Scene, blend_file: BlendFile) -> None:
    """Collection entries and pointer properties must survive the same file reload."""
    addon = registered((CollectionSettings,))
    group = bpy.types.PropertyGroup.bl_rna_get_subclass_py(addon.name(bpy.types.PropertyGroup, CollectionSettings.__name__))
    assert group is not None
    name = addon.identifier("collection_settings")

    with attached_property(bpy.types.Scene, name, bpy.props.PointerProperty(type=group)) as attached:
        settled(attached)
        settings = getattr(scene, name)
        first, second = settings.entries.add(), settings.entries.add()
        assert (first.weight, second.weight, settings.active.weight) == (2.5, 2.5, 2.5)
        first.weight, second.weight, settings.active.weight = 1.25, 4.5, 7.75

        restored = getattr(blend_file.reload(), name)
        assert tuple(entry.weight for entry in restored.entries) == (1.25, 4.5)
        assert restored.active.weight == 7.75
