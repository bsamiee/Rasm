"""Keep the renders Blender starts itself, and tell which stored one a render slot still holds."""

import bpy
from expression import Some

from rasm.blender_host.addons import Registered
from rasm.blender_host.scenes import emission_plane
from rasm.datablocks.rna.writes import written
from rasm.editors.interface.preferences import PreferencesPage
from rasm.render.capture.slots import holds_picture, slots_of
from rasm.review.history import HISTORY
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_history_keeps_each_render_blender_started(registered: Registered, camera_scene: bpy.types.Scene) -> None:
    """Store two native renders finished moments apart, and match each slot to its own."""
    history = HISTORY[registered((PreferencesPage(), HISTORY))]
    scene = camera_scene
    camera = scene.camera
    assert camera is not None
    camera.location.z = 4.0
    panel, _ = emission_plane(scene, size=8.0, name="Panel")
    material = panel.active_material
    assert material is not None
    scene.display.shading.light = "FLAT"
    scene.display.shading.color_type = "MATERIAL"
    settled(written(scene.render, ("engine",), "BLENDER_WORKBENCH"))
    scene.render.resolution_x, scene.render.resolution_y, scene.render.resolution_percentage = 12, 8, 100
    scene.render_keep_previous = 1

    for shade in (0.2, 0.6):
        material.diffuse_color = (shade, shade, shade, 1.0)
        assert bpy.ops.render.render() == {"FINISHED"}

    later, earlier = history.stored.renders
    assert history.stored.before(later) == Some(earlier)
    assert history.stored.latest(history.origin(scene)) == (later,)
    pictures = later.picture, earlier.picture
    last, previous = (slot for slot in slots_of(scene) if not slot.is_animation)
    assert [[settled(holds_picture(scene, slot, picture)) for picture in pictures] for slot in (last, previous)] == [[True, False], [False, True]]
