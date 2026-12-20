"""Render sessions: `StagedRender` CPU-stage capture/replay, `FollowUp` temporal planning & validation refusals, `RenderSet` lock/sync/conversion & `EffectSetups` entry locks, and `Preflight` audits."""

import datetime
from pathlib import Path
from typing import ClassVar, override

import bpy
from expression import Ok, Option, Some
import OpenImageIO
import pytest

from rasm.addons.commands.calls import Call
from rasm.addons.commands.operators import Empty
from rasm.addons.commands.results import Done
from rasm.addons.settings.attachments import Attachment
from rasm.blender_host.plugin import CallOp, Registered
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.order import Phase
from rasm.compositing.effects.records import Entry, Prepared, Stage, StagedEffect
from rasm.compositing.effects.registration import SceneEffects
from rasm.datablocks.rna.writes import written
from rasm.rasters.files.buffers import pixels
from rasm.records.faults import Outcome, Reason
from rasm.render_jobs.queues.inventory import FixedCamera, MarkedCamera, Marker
from rasm.render_outputs.paths.templates import ScenePaths
from rasm.render_sessions.execution.preflight import Preflight, preflight_ocio
from rasm.render_sessions.execution.render import RenderCall
from rasm.render_sessions.queues.follow_up import FollowUp, FollowUpSettings
from rasm.render_sessions.queues.plans import JobScope, Plan
from rasm.render_sessions.setups.conversion import render_set_convert
from rasm.render_sessions.setups.copies import render_set_add, render_set_restore
from rasm.render_sessions.setups.effects import EffectSetups
from rasm.render_sessions.setups.members import Category
from rasm.render_sessions.setups.sets import RenderSet
from rasm.render_sessions.setups.synchronization import render_set_lock, render_set_unsync
from rasm.render_sessions.staging.render import StagedRender
from rasm.testing.outcomes import refused, settled

# --- [MODELS] ---------------------------------------------------------------------------


class _CpuBoostRecord(StagedEffect, frozen=True, kw_only=True):
    """Test effect with a CPU `prepared` stage scaling captured pixels by `factor` and recording each invocation."""

    runs: ClassVar[list[tuple[tuple[int, ...], float]]] = []
    factor: float = 2.0

    @override
    def prepare(self, stage: Stage, /) -> Outcome[Option[Prepared]]:
        arr = settled(pixels(stage.image)).copy()
        arr[..., :3] *= self.factor
        self.runs.append((arr.shape, self.factor))
        buf = OpenImageIO.ImageBuf(stage.image.spec())
        buf.set_pixels(buf.roi, arr)
        return Ok(Some(buf))


# --- [OPERATIONS] -----------------------------------------------------------------------


def test_staged_render_runs_cpu_stage_and_restores_scene_and_entries(registered: Registered, camera_scene: bpy.types.Scene, monkeypatch: pytest.MonkeyPatch) -> None:
    """`StagedRender` captures compositor input, executes the CPU `prepared` stage on a tiny 8x8 render, and leaves authored entry groups, frame, and camera restored."""
    scene = camera_scene
    cam = scene.camera
    assert cam is not None
    cam.location = (0.0, -4.0, 0.0)
    settled(written(scene.render, ("engine",), "BLENDER_WORKBENCH"))
    scene.render.resolution_x, scene.render.resolution_y, scene.render.resolution_percentage = 8, 8, 100
    boost = CompositorEffect(_CpuBoostRecord)
    offered = SceneEffects(phases=(Phase(key="cpu", members=(boost,)),))
    staged = StagedRender(rows=offered)
    active = registered((offered, staged))

    entry = settled(offered.placed(active, scene, boost, Entry(_CpuBoostRecord(factor=2.5))))
    original_group = entry.node_group
    monkeypatch.setattr(scene.render, "use_lock_interface", False)
    scene.frame_set(3)

    runs: list[tuple[tuple[int, ...], float]] = []
    monkeypatch.setattr(_CpuBoostRecord, "runs", runs)
    result = settled(staged.rendered(active, scene, RenderCall(review=False)))
    assert "FINISHED" in result
    assert runs == [((8, 8, 4), 2.5)]
    assert entry.node_group == original_group
    assert scene.frame_current == 3
    assert scene.camera == cam
    assert scene.render.use_lock_interface is False


@pytest.mark.usefixtures("render_output_dir")
def test_followup_planning_respects_camera_cuts_and_refuses_invalid_scene_states(registered: Registered, scene: bpy.types.Scene) -> None:
    """`FollowUp.planned` computes neighbor frames respecting `MarkedCamera` cuts and refuses motion blur, active VSE strips, panoramic cameras, and unversioned templates."""
    followup = FollowUp(key="temporal_probe", form=FollowUpSettings, blended=lambda _settings, center, _previous, _following: Ok(center.color))
    paths_ext = ScenePaths()
    active = registered((paths_ext, followup))

    settings = settled(followup.settings.read(active, scene))
    settings.enabled = True
    settled(written(scene.render, ("engine",), "CYCLES"))
    scene.frame_start, scene.frame_end, scene.frame_step = 1, 4, 1

    cam_a_data, cam_b_data = bpy.data.cameras.new("CamA"), bpy.data.cameras.new("CamB")
    cam_a, cam_b = bpy.data.objects.new("CamA", cam_a_data), bpy.data.objects.new("CamB", cam_b_data)
    scene.collection.objects.link(cam_a)
    scene.collection.objects.link(cam_b)
    scene.camera = cam_a

    pathed = settled(paths_ext.bound(active))
    pathed.attached.struct(scene).template = "{layer}/v{version:3}/{frame:4}"
    cut_cam = MarkedCamera(camera="CamA", markers=(Marker(frame=1, camera="CamA"), Marker(frame=3, camera="CamB")))
    base_plan = Plan(moment=datetime.datetime(2026, 5, 1, tzinfo=datetime.UTC), scopes=(JobScope(scene=scene.name, camera=cut_cam),))
    planned = settled(followup.planned(active, base_plan))
    raw, followup_scope = planned.scopes
    assert raw.raw_frames == (1, 2, 3, 4)
    assert (followup_scope.raw_source, followup_scope.prerequisites) == (0, (0,))

    scene.render.use_motion_blur = True
    motion_fault, *extra = refused(followup.planned(active, base_plan), Reason.UNMET)
    assert not extra
    assert motion_fault.member == "Motion Blur off for the temporal Vector pass"
    scene.render.use_motion_blur = False

    cam_a_data.type = "PANO"
    refused(followup.planned(active, base_plan), Reason.OUTSIDE)
    cam_a_data.type = "PERSP"

    scene.sequence_editor_create().strips.new_effect(name="ColorStrip", type="COLOR", channel=1, frame_start=1, length=4)
    scene.render.use_sequencer = True
    sequencer_fault, *extra = refused(followup.planned(active, base_plan), Reason.UNMET)
    assert not extra
    assert sequencer_fault.member == "temporal render without active video sequencer output"
    scene.render.use_sequencer = False

    pathed.attached.struct(scene).template = "{layer}/{frame:4}"
    refused(followup.planned(active, Plan(moment=base_plan.moment, scopes=(JobScope(scene=scene.name, camera=FixedCamera(camera="CamA")),))), Reason.ABSENT)


def test_render_set_sync_unsync_lock_and_copies_layers_conversion(registered: Registered, call_op: CallOp, scene: bpy.types.Scene) -> None:
    """`RenderSet` copies member scenes, respects sync locks, syncs and unsyncs categories cleanly, and converts `COPIES <-> LAYERS`."""
    offered = SceneEffects(phases=(Phase(key="cpu", members=(CompositorEffect(_CpuBoostRecord),)),))
    cat = Category(key="frame_cat", settings=(("render", "resolution_x"), ("render", "resolution_y")), root=bpy.types.Scene)
    render_set = RenderSet(capture=EffectSetups(effects=offered), categories=(cat,))
    active = registered((offered, render_set))
    members = settled(render_set.bound(active))

    assert bpy.context.window_manager is not None
    members.sets.struct(bpy.context.window_manager).form = "COPIES"
    scene.render.resolution_x, scene.render.resolution_y = 1280, 720

    settled(call_op(active, render_set.commands[render_set_add].key))
    copies = settled(members.copies(bpy.context))
    assert len(copies) == 2
    member_scene = copies[1]

    scene.render.resolution_x = 1920
    sync_key = render_set.syncs[0].key
    settled(call_op(active, sync_key))
    assert member_scene.render.resolution_x == 1920

    settled(call_op(active, render_set.commands[render_set_unsync].key))
    assert member_scene.render.resolution_x == 1280

    with bpy.context.temp_override(scene=member_scene):
        settled(call_op(active, render_set.commands[render_set_lock].key))
    assert members.membership(member_scene).locked
    scene.render.resolution_x = 2560
    refused(call_op(active, sync_key), Reason.FAILED)
    assert member_scene.render.resolution_x == 1280

    convert_key = render_set.commands[render_set_convert].key
    settled(call_op(active, convert_key, {"form": "LAYERS"}))
    assert len(scene.view_layers) == 2
    settled(call_op(active, convert_key, {"form": "COPIES"}))
    assert len(settled(members.copies(bpy.context))) == 3

    settled(call_op(active, render_set.commands[render_set_restore].key))
    assert len(settled(members.copies(bpy.context))) == 1


def test_preflight_audits_missing_files_empty_slots_nodes_and_measures_geometry(registered: Registered, scene: bpy.types.Scene, tmp_path: Path) -> None:
    """`Preflight.audit_file` detects empty material slots, unlinked image/group nodes, and missing external files, while `measure_view_layer` reports exact vertex/face counts."""
    preflight = Preflight()
    settled(preflight_ocio())
    empty_att = Attachment(key="preflight_empty", form=Empty, owner=bpy.types.Scene)
    active = registered((preflight, empty_att))
    empty_props = settled(empty_att.read(active, scene))

    mesh = bpy.data.meshes.new("AuditMesh")
    mesh.from_pydata([(0, 0, 0), (1, 0, 0), (1, 1, 0), (0, 1, 0)], [], [(0, 1, 2, 3)])
    mesh.update()
    obj = bpy.data.objects.new("AuditObj", mesh)
    scene.collection.objects.link(obj)
    mesh.materials.append(None)

    mat = bpy.data.materials.new("BrokenMat")
    assert mat.node_tree is not None
    mat.node_tree.nodes.new("ShaderNodeTexImage")
    mat.node_tree.nodes.new("ShaderNodeGroup")

    missing_img = bpy.data.images.new("GhostTex", width=2, height=2)
    missing_img.source = "FILE"
    missing_img.filepath = str(tmp_path / "missing.png")

    empty_call = Call(identity=active, context=bpy.context, properties=empty_props)
    audit_answer = settled(preflight.audit_file(empty_call))
    assert isinstance(audit_answer, Done)
    assert len(audit_answer.skipped) >= 4
    assert all(fault.reason is Reason.ABSENT for fault in audit_answer.skipped)

    measure = settled(preflight.measure_view_layer(empty_call))
    assert isinstance(measure, Done)
    notes_text = " ".join(text for _, text in measure.notes)
    assert "Vertices 4" in notes_text
    assert "Faces 1" in notes_text
