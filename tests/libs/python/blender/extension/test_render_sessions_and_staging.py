"""Render sessions: `StagedRender` CPU-stage capture/replay, `FollowUp` temporal planning & validation refusals, `RenderSet` lock/sync/conversion & `EffectSetups` entry locks, and `Preflight` audits."""

from collections.abc import Callable
import datetime
from pathlib import Path
from typing import override

import bpy
from expression import Ok, Option, Some
import numpy as np
import OpenImageIO
from rasm_blender_testing.plugin import Registered

from rasm_extension.commands.operators import Call, called, Empty
from rasm_extension.data import Identity
from rasm_extension.nodes import Expr
from rasm_extension.render import (
    Category,
    CompositorEffect,
    CompositorRecord,
    EffectSetups,
    Entry,
    FollowUp,
    FollowUpSettings,
    GraphInputs,
    JobScope,
    OfferedEffects,
    Phase,
    Plan,
    Preflight,
    Prepared,
    render_set_add,
    render_set_convert,
    render_set_lock,
    render_set_restore,
    render_set_unsync,
    RenderCall,
    RenderSet,
    ScenePaths,
    Stage,
    StagedRender,
    TemporalPlane,
)
from rasm_extension.settings import Attachment
from rasm_imaging import pixels
from rasm_records import Outcome, Reason
from rasm_rendering import FixedCamera, MarkedCamera, Marker
from rasm_testing import refused, settled

# --- [MODELS] ---------------------------------------------------------------------------


class _CpuBoostRecord(CompositorRecord, frozen=True):
    """Test effect with a CPU `prepared` stage scaling captured pixels by `factor`."""

    factor: float = 2.0

    @override
    def graph(self, shell: GraphInputs) -> Outcome[Expr]:
        return Ok(shell.color)

    @property
    @override
    def prepared(self) -> Callable[[Stage], Outcome[Option[Prepared]]] | None:
        factor = self.factor

        def _stage(stage: Stage) -> Outcome[Option[Prepared]]:
            arr = settled(pixels(stage.image)).copy()
            arr[..., :3] *= factor
            buf = OpenImageIO.ImageBuf(stage.image.spec())
            buf.set_pixels(buf.roi, arr)
            return Ok(Some(buf))

        return _stage


class _TemporalSettings(FollowUpSettings):
    """Minimal follow-up settings group for temporal planning tests."""


# --- [OPERATIONS] -----------------------------------------------------------------------


def _tiny_render_scene(scene: bpy.types.Scene) -> bpy.types.Object:
    scene.render.engine = "BLENDER_WORKBENCH"
    scene.render.resolution_x = 8
    scene.render.resolution_y = 8
    scene.render.resolution_percentage = 100
    scene.render.use_compositing = True
    cam_data = bpy.data.cameras.new("StageCam")
    cam = bpy.data.objects.new("StageCam", cam_data)
    cam.location = (0.0, -4.0, 0.0)
    scene.collection.objects.link(cam)
    scene.camera = cam
    return cam


def test_staged_render_runs_cpu_stage_and_restores_scene_and_entries(registered: Registered, scene: bpy.types.Scene) -> None:
    """`StagedRender` captures compositor input, executes the CPU `prepared` stage on a tiny 8x8 render, and leaves authored entry groups, frame, and camera restored."""
    cam = _tiny_render_scene(scene)
    boost = CompositorEffect(record=_CpuBoostRecord)
    offered = OfferedEffects(phases=(Phase(key="cpu", members=(boost,)),))
    staged = StagedRender(rows=offered)
    active = registered((offered, staged))

    entry = settled(offered.placed(active, scene, boost, Entry(record=_CpuBoostRecord(factor=2.5))))
    original_group = entry.node_group
    scene.frame_set(3)

    result = settled(staged.rendered(active, scene, RenderCall(animation=False, write_still=False, review=False)))
    assert "FINISHED" in result
    assert entry.node_group == original_group
    assert scene.frame_current == 3
    assert scene.camera == cam


def test_followup_planning_respects_camera_cuts_and_refuses_invalid_scene_states(registered: Registered, scene: bpy.types.Scene, tmp_path: Path) -> None:
    """`FollowUp.planned` computes neighbor frames respecting `MarkedCamera` cuts and refuses motion blur, active VSE strips, panoramic cameras, and unversioned templates."""
    followup = FollowUp(key="temporal_probe", form=_TemporalSettings, blended=lambda _s, center, _prev, _nxt: center[0])
    paths_ext = ScenePaths()
    active = registered((paths_ext, followup))

    settings = settled(followup.settings.read(active, scene))
    settings.enabled = True
    scene.render.engine = "CYCLES"
    scene.frame_start, scene.frame_end, scene.frame_step = 1, 4, 1

    cam_a = bpy.data.objects.new("CamA", bpy.data.cameras.new("CamA"))
    cam_b = bpy.data.objects.new("CamB", bpy.data.cameras.new("CamB"))
    scene.collection.objects.link(cam_a)
    scene.collection.objects.link(cam_b)
    scene.camera = cam_a

    pathed = settled(paths_ext.bound(active))
    out_dir = tmp_path / "temporal"
    out_dir.mkdir()
    assert bpy.context.preferences is not None
    prior_out = bpy.context.preferences.filepaths.render_output_directory
    bpy.context.preferences.filepaths.render_output_directory = str(out_dir)
    try:
        pathed.attached.struct(scene).template = "{layer}/v{version:3}/{frame:4}"
        cut_cam = MarkedCamera(camera="CamA", markers=(Marker(frame=1, camera="CamA"), Marker(frame=3, camera="CamB")))
        base_plan = Plan(moment=datetime.datetime(2026, 5, 1, tzinfo=datetime.UTC), scopes=(JobScope(scene=scene.name, camera=cut_cam),))
        planned = settled(followup.planned(active, base_plan))
        assert len(planned.scopes) == 2
        assert planned.scopes[0].raw_frames == (1, 2, 3, 4)
        assert planned.scopes[1].raw_source == 0
        assert planned.scopes[1].prerequisites == (0,)

        center: TemporalPlane = (np.ones((2, 2, 4), dtype=np.float32), np.zeros((2, 2, 4), dtype=np.float32))
        np.testing.assert_array_equal(settled(followup.blended_frame(active, scene, center, None, None)), center[0])

        scene.render.use_motion_blur = True
        refused(followup.planned(active, base_plan), Reason.OUTSIDE)
        scene.render.use_motion_blur = False

        cam_a.data.type = "PANO"  # type: ignore[union-attr]
        refused(followup.planned(active, base_plan), Reason.OUTSIDE)
        cam_a.data.type = "PERSP"  # type: ignore[union-attr]

        scene.sequence_editor_create()
        assert scene.sequence_editor is not None
        scene.sequence_editor.strips.new_effect(name="ColorStrip", type="COLOR", channel=1, frame_start=1, length=4)
        scene.render.use_sequencer = True
        refused(followup.planned(active, base_plan), Reason.OUTSIDE)
        scene.render.use_sequencer = False

        pathed.attached.struct(scene).template = "{layer}/{frame:4}"
        refused(followup.planned(active, Plan(moment=base_plan.moment, scopes=(JobScope(scene=scene.name, camera=FixedCamera(camera="CamA")),))), Reason.ABSENT)
    finally:
        bpy.context.preferences.filepaths.render_output_directory = prior_out


def _op(active: Identity, key: str) -> object:
    return getattr(getattr(bpy.ops, active.manifest.id), key)


def test_render_set_sync_unsync_lock_and_copies_layers_conversion(registered: Registered, scene: bpy.types.Scene) -> None:
    """`RenderSet` copies member scenes, respects sync locks, syncs and unsyncs categories cleanly, and converts `COPIES <-> LAYERS`."""
    offered = OfferedEffects(phases=(Phase(key="cpu", members=(CompositorEffect(record=_CpuBoostRecord),)),))
    cat = Category(key="frame_cat", settings=(("render", "resolution_x"), ("render", "resolution_y")), root=bpy.types.Scene)
    render_set = RenderSet(capture=EffectSetups(effects=offered), categories=(cat,))
    active = registered((offered, render_set))
    members = settled(render_set.bound(active))

    assert bpy.context.window_manager is not None
    members.sets.struct(bpy.context.window_manager).form = "COPIES"
    scene.render.resolution_x = 1280
    scene.render.resolution_y = 720

    add_op = _op(active, render_set.commands[render_set_add].key)
    assert settled(called(add_op, {})) == frozenset({"FINISHED"})  # type: ignore[arg-type]
    copies = settled(members.copies(bpy.context))
    assert len(copies) == 2
    member_scene = copies[1]

    scene.render.resolution_x = 1920
    sync_op = _op(active, render_set.syncs[0].key)
    assert settled(called(sync_op, {})) == frozenset({"FINISHED"})  # type: ignore[arg-type]
    assert member_scene.render.resolution_x == 1920

    unsync_op = _op(active, render_set.commands[render_set_unsync].key)
    assert settled(called(unsync_op, {})) == frozenset({"FINISHED"})  # type: ignore[arg-type]
    assert member_scene.render.resolution_x == 1280

    with bpy.context.temp_override(scene=member_scene):
        assert settled(called(_op(active, render_set.commands[render_set_lock].key), {})) == frozenset({"FINISHED"})  # type: ignore[arg-type]
    assert members.membership(member_scene).locked is True
    scene.render.resolution_x = 2560
    refused(called(sync_op, {}), Reason.FAILED)  # type: ignore[arg-type]
    assert member_scene.render.resolution_x == 1280

    convert_op = _op(active, render_set.commands[render_set_convert].key)
    assert settled(called(convert_op, {"form": "LAYERS"})) == frozenset({"FINISHED"})  # type: ignore[arg-type]
    assert len(scene.view_layers) == 2
    assert settled(called(convert_op, {"form": "COPIES"})) == frozenset({"FINISHED"})  # type: ignore[arg-type]
    assert len(settled(members.copies(bpy.context))) == 3

    restore_op = _op(active, render_set.commands[render_set_restore].key)
    assert settled(called(restore_op, {})) == frozenset({"FINISHED"})  # type: ignore[arg-type]
    assert len(settled(members.copies(bpy.context))) == 1


def test_preflight_audits_missing_files_empty_slots_nodes_and_measures_geometry(registered: Registered, scene: bpy.types.Scene) -> None:
    """`Preflight.audit_file` detects empty material slots, unlinked image/group nodes, and missing external files, while `measure_view_layer` reports exact vertex/face counts."""
    preflight = Preflight()
    empty_att = Attachment(key="preflight_empty", form=Empty, owner=bpy.types.Scene)
    active = registered((preflight, empty_att))
    empty_props = settled(empty_att.read(active, scene))

    mesh = bpy.data.meshes.new("AuditMesh")
    mesh.from_pydata([(0, 0, 0), (1, 0, 0), (1, 1, 0), (0, 1, 0)], [], [(0, 1, 2, 3)])
    mesh.update()
    obj = bpy.data.objects.new("AuditObj", mesh)
    scene.collection.objects.link(obj)
    obj.data.materials.append(None)  # type: ignore[union-attr]

    mat = bpy.data.materials.new("BrokenMat")
    assert mat.node_tree is not None
    mat.node_tree.nodes.new("ShaderNodeTexImage")
    mat.node_tree.nodes.new("ShaderNodeGroup")

    missing_img = bpy.data.images.new("GhostTex", width=2, height=2)
    missing_img.source = "FILE"
    missing_img.filepath = "/nonexistent/rasm_audit_missing_file.png"

    empty_call = Call(identity=active, context=bpy.context, properties=empty_props)
    audit_answer = settled(preflight.audit_file(empty_call))
    assert len(audit_answer.skipped) >= 4
    assert all(fault.reason is Reason.ABSENT for fault in audit_answer.skipped)

    measure = settled(preflight.measure_view_layer(empty_call))
    notes_text = " ".join(text for _, text in measure.notes)
    assert "Vertices 4" in notes_text
    assert "Faces 1" in notes_text
