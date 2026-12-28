"""Copies of a scene that share the settings of the one they come from."""

import bpy

from rasm.blender_host.addons import Registered
from rasm.datablocks.operators import call_operator
from rasm.records.faults import Outcome, Reason
from rasm.render.sets.controls import RenderSet
from rasm.render.sets.members import Category
from rasm.render.sets.setups import SettingSetups
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_a_member_follows_its_source_until_it_is_locked_and_stays_locked_as_a_view_layer(registered: Registered, scene: bpy.types.Scene) -> None:
    """Sync the width of a copy, take it back, and refuse to sync a locked one, which keeps its lock in the other form."""
    render_set = RenderSet(capture=SettingSetups(), categories=(Category(key="frame", settings=("render.resolution_x",), root=bpy.types.Scene),))
    addon = registered((render_set,))
    members = settled(render_set.bound(addon))
    (sync,) = render_set.syncs
    assert bpy.context.window_manager is not None
    members.sets.struct(bpy.context.window_manager).form = "COPIES"

    def called(key: str, **properties: str) -> Outcome[object]:
        return call_operator(addon.name(bpy.types.Operator, key), properties)

    scene.render.resolution_x = 1280
    settled(called(render_set.add.key))
    _, member = settled(members.copies(bpy.context))
    scene.render.resolution_x = 1920
    settled(called(sync.key))
    assert member.render.resolution_x == 1920
    settled(called(render_set.unsync.key))
    assert member.render.resolution_x == 1280

    with bpy.context.temp_override(scene=member):
        settled(called(render_set.lock.key))
    refused(called(sync.key), Reason.FAILED)
    assert member.render.resolution_x == 1280

    name = member.name
    settled(called(render_set.convert.key, form="LAYERS"))
    assert members.membership(scene.view_layers[name]).locked
    settled(called(render_set.convert.key, form="COPIES"))
    settled(called(render_set.restore.key))
    assert settled(members.copies(bpy.context)) == (scene,)
