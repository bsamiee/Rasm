"""Light linking across object and collection receivers."""

from contextlib import ExitStack

import bpy
from expression import Some

from rasm.blender_host.plugin import Registered
from rasm.scene_editing.lights.linking import LightLinks, linked, RECEIVERS
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_receiver_states_preserve_mixed_members_and_restore_on_scope_exit(registered: Registered, scene: bpy.types.Scene) -> None:
    """Restore the original include and exclude states of every receiver."""
    identity = registered(tuple(LightLinks.sets.values()))
    emitter = bpy.data.objects.new("Lamp", bpy.data.lights.new("Lamp", "AREA"))
    subject = bpy.data.objects.new("Subject", None)
    bounce = bpy.data.objects.new("Bounce", None)
    flag = bpy.data.collections.new("Flag")
    scene.collection.children.link(flag)
    for item in (emitter, subject, bounce):
        scene.collection.objects.link(item)

    receivers = settled(linked(emitter, RECEIVERS, (subject,), emitter, identity))
    with ExitStack() as restore:
        settled(linked(emitter, RECEIVERS, {subject: "EXCLUDE", bounce: "INCLUDE", flag: "INCLUDE"}, emitter, identity, scope=Some(restore)))
        assert emitter.light_linking.receiver_collection == receivers
        assert {member: entry.light_linking.link_state for member, entry in zip(receivers.objects, receivers.collection_objects, strict=True)} == {subject: "EXCLUDE", bounce: "INCLUDE"}
        assert {member: entry.light_linking.link_state for member, entry in zip(receivers.children, receivers.collection_children, strict=True)} == {flag: "INCLUDE"}

    assert emitter.light_linking.receiver_collection == receivers
    assert {member: entry.light_linking.link_state for member, entry in zip(receivers.objects, receivers.collection_objects, strict=True)} == {subject: "INCLUDE"}
    assert not receivers.children
