"""Renders queued for a second pass that reads the frames beside each one."""

import datetime

import bpy
import pytest

from rasm.blender_host.addons import Registered
from rasm.datablocks.rna.writes import write
from rasm.records.faults import Outcome, Reason
from rasm.render.paths.templates import ScenePaths
from rasm.render.queues.plans import JobScope, Plan
from rasm.render.queues.temporal import temporal_denoise
from rasm.render_jobs.queues.jobs import JobCamera, Marker
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.usefixtures("render_output_directory")
def test_followup_planning_respects_camera_cuts_and_refuses_invalid_scene_states(registered: Registered, scene: bpy.types.Scene) -> None:
    """Exclude cross-cut neighbors when planning a stepped frame range."""
    paths = ScenePaths()
    addon = registered((paths, temporal_denoise))
    settled(temporal_denoise.settings.read(addon, scene)).enabled = True
    settled(write(scene, {"render.engine": "CYCLES", "frame_start": 1, "frame_end": 7, "frame_step": 3}))
    optics, other = bpy.data.cameras.new("CamA"), bpy.data.cameras.new("CamB")
    for lens in (optics, other):
        scene.collection.objects.link(bpy.data.objects.new(lens.name, lens))
    scene.camera = scene.objects["CamA"]
    outputs = settled(paths.attachment.read(addon, scene))
    outputs.template = "{layer}/v{version:3}/{frame:4}"
    cut = JobCamera(markers=(Marker(frame=1, camera="CamA"), Marker(frame=5, camera="CamB")))
    plan = Plan(moment=datetime.datetime(2026, 5, 1, tzinfo=datetime.UTC), scopes=(JobScope(scene=scene.name, camera=cut),))

    def planned() -> Outcome[Plan]:
        return temporal_denoise.planned(addon, plan)

    raw, delivery = settled(planned()).scopes
    assert raw.raw_frames == (1, 2, 3, 4, 6, 7)
    assert (delivery.raw_source, delivery.prerequisites) == (0, (0,))

    scene.render.use_motion_blur = True
    (motion,) = refused(planned(), Reason.UNMET)
    assert motion.member == "Motion Blur off for the temporal Vector pass"
    scene.render.use_motion_blur, optics.type = False, "PANO"
    refused(planned(), Reason.OUTSIDE)
    optics.type, scene.render.use_sequencer = "PERSP", True
    scene.sequence_editor_create().strips.new_effect(name="ColorStrip", type="COLOR", channel=1, frame_start=1, length=4)
    (sequencer,) = refused(planned(), Reason.UNMET)
    assert sequencer.member == "temporal render without active video sequencer output"
    scene.render.use_sequencer, outputs.template = False, "{layer}/{frame:4}"
    refused(planned(), Reason.ABSENT)
