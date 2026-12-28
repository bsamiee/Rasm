"""Replay prepared renders, plan temporal jobs, and edit related render setups."""

import datetime
from pathlib import Path
from typing import ClassVar, override

import bpy
from expression import Ok, Option, Some
import numpy
from numpy.typing import NDArray
import OpenImageIO
import pytest
from rasm.addons.operators.operator import Call
from rasm.addons.operators.results import Finished
from rasm.addons.settings.attachments import Attachment
from rasm.blender_host.addons import Registered
from rasm.blender_host.pixels import assert_pixels_close, read_exr
from rasm.blender_host.scenes import emission_plane
from rasm.compositing.effects.installation import CompositorEffect
from rasm.compositing.effects.order import Phase
from rasm.compositing.effects.records import Entry, Prepared, Stage, StagedEffect
from rasm.compositing.effects.registration import SceneEffects
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.writes import written
from rasm.rasters.files.buffers import pixels
from rasm.records.faults import Outcome, Reason
from rasm.render_jobs.queues.inventory import FixedCamera, MarkedCamera, Marker
from rasm.render_outputs.paths.templates import ScenePaths
from rasm.render_sessions.execution.preflight import Preflight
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

# --- [FIXTURES] -------------------------------------------------------------------------


class _CpuBoostRecord(StagedEffect, frozen=True, kw_only=True):
    """Scale a captured image before replaying the compositor."""

    incoming: ClassVar[list[NDArray[numpy.float32]]] = []
    factor: float = 2.0

    @override
    def prepare(self, stage: Stage, /) -> Outcome[Option[Prepared]]:
        source = settled(pixels(stage.image)).copy()
        self.incoming.append(source)
        arr = source * numpy.array((self.factor, self.factor, self.factor, 1.0), dtype=numpy.float32)
        buf = OpenImageIO.ImageBuf(stage.image.spec())
        buf.set_pixels(buf.roi, arr)
        return Ok(Some(buf))


# --- [TESTS] ----------------------------------------------------------------------------


def test_staged_render_writes_prepared_pixels_and_restores_authored_scene(registered: Registered, camera_scene: bpy.types.Scene, monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    """Write CPU-prepared pixels and restore native render state."""
    scene = camera_scene
    camera = scene.camera
    assert camera is not None
    camera.location.z = 4.0
    panel, _ = emission_plane(scene, size=8.0, name="Panel")
    material = panel.active_material
    assert material is not None
    material.diffuse_color = (0.2, 0.4, 0.3, 1.0)
    scene.display.shading.light = "FLAT"
    scene.display.shading.color_type = "MATERIAL"

    render = scene.render
    settled(written(render, ("engine",), "BLENDER_WORKBENCH"))
    path = tmp_path / "prepared.exr"
    render.resolution_x, render.resolution_y, render.resolution_percentage = 12, 8, 100
    render.filepath, render.use_file_extension, render.use_lock_interface = str(path), False, False
    render.image_settings.file_format = "OPEN_EXR"
    render.image_settings.color_mode = "RGBA"
    render.image_settings.color_depth = "32"
    scene.frame_set(3, subframe=0.25)

    boost = CompositorEffect(_CpuBoostRecord)
    offered = SceneEffects(phases=(Phase(key="cpu", members=(boost,)),))
    staged = StagedRender(rows=offered)
    active = registered((offered, staged))
    factor = 2.5
    entry = settled(offered.placed(active, scene, boost, Entry(_CpuBoostRecord(factor=factor))))
    original_group = entry.node_group
    incoming: list[NDArray[numpy.float32]] = []
    monkeypatch.setattr(_CpuBoostRecord, "incoming", incoming)

    assert settled(staged.rendered(active, scene, RenderCall(write_still=True, review=False))) == {"FINISHED"}

    (source,) = incoming
    assert source.shape == (8, 12, 4)
    assert float(source[4, 6, 1]) > 0.1
    expected = source * numpy.array((factor, factor, factor, 1.0), dtype=numpy.float32)
    assert_pixels_close(read_exr(path), expected, atol=1e-3)
    assert (entry.node_group, scene.camera, scene.frame_current, scene.frame_subframe) == (original_group, camera, 3, 0.25)
    assert (render.engine, render.use_lock_interface, render.filepath) == ("BLENDER_WORKBENCH", False, str(path))


@pytest.mark.usefixtures("render_output_directory")
def test_followup_planning_respects_camera_cuts_and_refuses_invalid_scene_states(registered: Registered, scene: bpy.types.Scene) -> None:
    """Exclude cross-cut neighbors when planning a stepped frame range."""
    followup = FollowUp(key="temporal_probe", form=FollowUpSettings, blended=lambda _settings, center, _previous, _following: Ok(center.color))
    paths_ext = ScenePaths()
    active = registered((paths_ext, followup))

    settings = settled(followup.settings.read(active, scene))
    settings.enabled = True
    settled(written(scene.render, ("engine",), "CYCLES"))
    scene.frame_start, scene.frame_end, scene.frame_step = 1, 7, 3

    cam_a_data, cam_b_data = bpy.data.cameras.new("CamA"), bpy.data.cameras.new("CamB")
    cam_a, cam_b = bpy.data.objects.new("CamA", cam_a_data), bpy.data.objects.new("CamB", cam_b_data)
    scene.collection.objects.link(cam_a)
    scene.collection.objects.link(cam_b)
    scene.camera = cam_a

    pathed = settled(paths_ext.bound(active))
    pathed.attached.struct(scene).template = "{layer}/v{version:3}/{frame:4}"
    cut_cam = MarkedCamera(camera="CamA", markers=(Marker(frame=1, camera="CamA"), Marker(frame=5, camera="CamB")))
    base_plan = Plan(moment=datetime.datetime(2026, 5, 1, tzinfo=datetime.UTC), scopes=(JobScope(scene=scene.name, camera=cut_cam),))
    planned = settled(followup.planned(active, base_plan))
    raw, followup_scope = planned.scopes
    assert raw.raw_frames == (1, 2, 3, 4, 6, 7)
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


def test_render_set_sync_unsync_lock_and_copies_layers_conversion(registered: Registered, scene: bpy.types.Scene) -> None:
    """Apply synchronization and membership changes across copies and layers."""
    offered = SceneEffects(phases=(Phase(key="cpu", members=(CompositorEffect(_CpuBoostRecord),)),))
    cat = Category(key="frame_cat", settings=(("render", "resolution_x"), ("render", "resolution_y")), root=bpy.types.Scene)
    render_set = RenderSet(capture=EffectSetups(effects=offered), categories=(cat,))
    active = registered((offered, render_set))
    members = settled(render_set.bound(active))

    assert bpy.context.window_manager is not None
    members.sets.struct(bpy.context.window_manager).form = "COPIES"
    scene.render.resolution_x, scene.render.resolution_y = 1280, 720

    settled(call_operator(active.name(bpy.types.Operator, render_set.commands[render_set_add].key), {}))
    copies = settled(members.copies(bpy.context))
    source_scene, member_scene = copies
    assert source_scene == scene

    scene.render.resolution_x = 1920
    sync_key = render_set.syncs[0].key
    settled(call_operator(active.name(bpy.types.Operator, sync_key), {}))
    assert member_scene.render.resolution_x == 1920

    settled(call_operator(active.name(bpy.types.Operator, render_set.commands[render_set_unsync].key), {}))
    assert member_scene.render.resolution_x == 1280

    with bpy.context.temp_override(scene=member_scene):
        settled(call_operator(active.name(bpy.types.Operator, render_set.commands[render_set_lock].key), {}))
    assert members.membership(member_scene).locked
    scene.render.resolution_x = 2560
    refused(call_operator(active.name(bpy.types.Operator, sync_key), {}), Reason.FAILED)
    assert member_scene.render.resolution_x == 1280

    convert_key = render_set.commands[render_set_convert].key
    settled(call_operator(active.name(bpy.types.Operator, convert_key), {"form": "LAYERS"}))
    assert tuple(layer.use for layer in scene.view_layers) == (True, True)
    settled(call_operator(active.name(bpy.types.Operator, convert_key), {"form": "COPIES"}))
    assert len(settled(members.copies(bpy.context))) == 3

    settled(call_operator(active.name(bpy.types.Operator, render_set.commands[render_set_restore].key), {}))
    assert settled(members.copies(bpy.context)) == (scene,)


class Settings(bpy.types.PropertyGroup):
    """Form without a setting."""


def test_preflight_audits_missing_files_empty_slots_nodes_and_measures_geometry(registered: Registered, scene: bpy.types.Scene, tmp_path: Path) -> None:
    """Report exact missing references and evaluated mesh counts."""
    preflight = Preflight()
    empty_att = Attachment(key="preflight_empty", form=Settings, owner=bpy.types.Scene)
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

    empty_call = Call(addon=active, context=bpy.context, properties=empty_props)
    audit_answer = settled(preflight.audit_file(empty_call))
    assert isinstance(audit_answer, Finished)
    assert {(fault.reason, fault.member) for fault in audit_answer.skipped} == {
        (Reason.ABSENT, "0"),
        (Reason.ABSENT, "image"),
        (Reason.ABSENT, "node_tree"),
        (Reason.ABSENT, str(tmp_path / "missing.png")),
    }

    measure = settled(preflight.measure_view_layer(empty_call))
    assert isinstance(measure, Finished)
    assert measure.reports[:4] == (("INFO", "Objects 1"), ("INFO", "Vertices 4"), ("INFO", "Faces 1"), ("INFO", "Triangles 2"))
