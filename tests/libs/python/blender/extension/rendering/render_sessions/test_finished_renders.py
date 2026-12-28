"""Keep the renders Blender starts itself, and tell which stored one a render slot still holds."""

import bpy
import PyOpenColorIO

from rasm.blender_host.addons import Registered
from rasm.blender_host.scenes import emission_plane
from rasm.datablocks.rna.writes import written
from rasm.editors.interface.preferences import PreferencesPage
from rasm.render.capture.frames import picture_hash
from rasm.render.capture.slots import holds_picture, slots_of
from rasm.review.history import RenderHistory
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_history_keeps_each_render_blender_started(registered: Registered, camera_scene: bpy.types.Scene, ocio_config: PyOpenColorIO.Config) -> None:
    """Store two native renders finished moments apart, and match each slot to its own."""
    history = RenderHistory()
    active = registered((PreferencesPage(), history))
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

    later, earlier = settled(history.held(active)).history.past
    pictures = tuple(settled(picture_hash(settled(history.completed(active, entry.value, ocio_config)).file)) for entry in (later, earlier))
    last, previous = (slot for slot in slots_of(scene) if not slot.is_animation)
    assert [[settled(holds_picture(scene, slot, picture)) for picture in pictures] for slot in (last, previous)] == [[True, False], [False, True]]
