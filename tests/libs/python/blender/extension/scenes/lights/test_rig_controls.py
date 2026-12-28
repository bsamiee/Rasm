"""Rigs an add-on places over settings that no longer read."""

import bpy
import msgspec

from rasm.blender_host.addons import Registered
from rasm.datablocks.snapshots.storage import RecordProperty
from rasm.lights.panels.rig_controls import LightRig, rig_state, RigState
from rasm.records.faults import Reason
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_placing_a_rig_again_replaces_settings_that_no_longer_read(registered: Registered, scene: bpy.types.Scene) -> None:
    """Start from the default settings, as a person has no other way to see that the rig must go first."""
    mesh = bpy.data.meshes.new("Box")
    mesh.from_pydata([(x, y, z) for x in (-1.0, 1.0) for y in (-1.0, 1.0) for z in (0.0, 2.0)], (), ())
    box = bpy.data.objects.new("Box", mesh)
    scene.collection.objects.link(box)
    scene.view_layers[0].objects.active = box
    addon = registered((LightRig(),))
    namespace = addon.manifest.id
    place = getattr(bpy.ops, namespace).rig_place
    assert place() == {"FINISHED"}
    (rig,) = (item for item in scene.objects if item.type == "EMPTY")
    settled(RecordProperty.of(namespace, "rig_state", msgspec.msgpack.Decoder(dict[str, int])).write(rig, {"rig": 3}))
    refused(rig_state(addon, rig), Reason.OUTSIDE)

    assert place() == {"FINISHED"}

    assert [item for item in scene.objects if item.type == "EMPTY"] == [rig]
    assert settled(rig_state(addon, rig)) == RigState()
    assert any(isinstance(item.data, bpy.types.Light) for item in scene.objects)
