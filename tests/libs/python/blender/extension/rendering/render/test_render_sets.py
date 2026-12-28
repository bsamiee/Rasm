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


def test_render_set_sync_unsync_lock_and_copies_layers_conversion(registered: Registered, scene: bpy.types.Scene) -> None:
    """Apply synchronization and membership changes across copies and layers."""
    render_set = RenderSet(capture=SettingSetups(), categories=(Category(key="frame_cat", settings=("render.resolution_x", "render.resolution_y"), root=bpy.types.Scene),))
    addon = registered((render_set,))
    members = settled(render_set.bound(addon))
    (sync,) = render_set.syncs
    assert bpy.context.window_manager is not None
    members.sets.struct(bpy.context.window_manager).form = "COPIES"

    def called(key: str, **properties: str) -> Outcome[object]:
        return call_operator(addon.name(bpy.types.Operator, key), properties)

    scene.render.resolution_x, scene.render.resolution_y = 1280, 720
    settled(called(render_set.add.key))
    source, member = settled(members.copies(bpy.context))
    assert source == scene

    scene.render.resolution_x = 1920
    settled(called(sync.key))
    assert member.render.resolution_x == 1920
    settled(called(render_set.unsync.key))
    assert member.render.resolution_x == 1280

    with bpy.context.temp_override(scene=member):
        settled(called(render_set.lock.key))
    assert members.membership(member).locked
    scene.render.resolution_x = 2560
    refused(called(sync.key), Reason.FAILED)
    assert member.render.resolution_x == 1280

    settled(called(render_set.convert.key, form="LAYERS"))
    assert tuple(layer.use for layer in scene.view_layers) == (True, True)
    settled(called(render_set.convert.key, form="COPIES"))
    assert len(settled(members.copies(bpy.context))) == 3

    settled(called(render_set.restore.key))
    assert settled(members.copies(bpy.context)) == (scene,)
