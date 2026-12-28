"""Renders queued for a second pass that reads the frames beside each one."""

import datetime

import bpy
import pytest
from rasm.render_jobs.queues.inventory import FixedCamera

from rasm.blender_host.addons import Registered
from rasm.blender_host.scenes import use_cycles
from rasm.records.faults import Outcome, Reason
from rasm.render.paths.templates import ScenePaths
from rasm.render.queues.plans import JobScope, Plan
from rasm.render.queues.temporal import temporal_denoise
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.usefixtures("render_output_directory")
def test_a_scene_without_true_motion_vectors_is_refused_before_it_renders(registered: Registered, camera_scene: bpy.types.Scene) -> None:
    """Motion blur, a panorama and strips over the picture each stop a plan the scene passes without them, as does a path both passes would write to."""
    paths, camera, frame = ScenePaths(), camera_scene.camera, camera_scene.render
    assert camera is not None
    optics = camera.data
    assert isinstance(optics, bpy.types.Camera)
    addon = registered((paths, temporal_denoise))
    use_cycles(camera_scene)
    settled(temporal_denoise.settings.read(addon, camera_scene)).enabled = True
    outputs = settled(paths.attachment.read(addon, camera_scene))
    outputs.template = "{layer}/v{version:3}/{frame:4}"
    plan = Plan(moment=datetime.datetime(2026, 5, 1, tzinfo=datetime.UTC), scopes=(JobScope(scene=camera_scene.name, camera=FixedCamera(camera=camera.name)),))

    def planned() -> Outcome[Plan]:
        return temporal_denoise.planned(addon, plan)

    assert [scope.raw_source for scope in settled(planned()).scopes] == [None, 0]
    frame.use_motion_blur = True
    refused(planned(), Reason.UNMET)
    frame.use_motion_blur, optics.type = False, "PANO"
    refused(planned(), Reason.OUTSIDE)
    optics.type, frame.use_sequencer = "PERSP", True
    camera_scene.sequence_editor_create().strips.new_effect(name="Title", type="COLOR", channel=1, frame_start=1, length=4)
    refused(planned(), Reason.UNMET)
    frame.use_sequencer, outputs.template = False, "{layer}/{frame:4}"
    refused(planned(), Reason.ABSENT)
