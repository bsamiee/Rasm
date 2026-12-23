"""Camera unprojection against Blender's native camera coordinate conversion."""

from typing import Literal

import bpy
from bpy_extras.object_utils import world_to_camera_view
import pytest

from rasm.records.faults import Reason
from rasm.scene_editing.cameras.projection import CameraProjection
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize("kind", ["PERSP", "ORTHO"])
def test_unproject_returns_world_point_at_camera_depth(scene: bpy.types.Scene, kind: Literal["PERSP", "ORTHO"]) -> None:
    """Recover a world position from image coordinates and camera depth."""
    lens = bpy.data.cameras.new("Off-axis lens")
    lens.type = kind
    lens.shift_x = 0.13
    lens.shift_y = -0.15
    camera = bpy.data.objects.new(lens.name, lens)
    camera.location = (1.5, -1.0, 2.0)
    camera.rotation_euler = (0.12, -0.27, 0.44)
    scene.collection.objects.link(camera)
    scene.camera = camera
    scene.render.resolution_x = 730
    scene.render.resolution_y = 500
    scene.render.pixel_aspect_x = 1.2

    projection = settled(CameraProjection.for_scene(camera, scene, bpy.context.evaluated_depsgraph_get()))
    samples = ((0.19, 0.81, 4.5), (1.08, 0.26, 1.75))
    for u, v, depth in samples:
        position = settled(projection.unproject((u, v), depth))
        assert world_to_camera_view(scene, camera, position).to_tuple() == pytest.approx((u, v, depth), abs=1e-5)

    refused(projection.unproject((0.19, 0.81), 0.0), Reason.OUTSIDE)
