"""Scene collections (`duplicated`, `grouped`, `ungrouped`, `deleted`, `instanced`), cameras (`widened`, `framed`), modifiers (`subdivision_levels`), and lights (`light_solo`, `light_bulk`, `light_groups_assign`, `light_split`/`light_unsplit`, `sun_place`/`sun_remove`)."""

import bpy
from expression import NOTHING, Some
import numpy
import pytest

from rasm.blender.data import written
import rasm.blender.scene
from rasm.blender.scene.cameras import camera_type, framed, widened
from rasm.blender.settings import Attachment
from rasm.blender_host.plugin import CallOp, Registered
from rasm.records import Reason
from rasm.testing import refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def test_collections_duplicated_remaps_pointers_preserves_order_and_rolls_back(scene: bpy.types.Scene) -> None:
    """`duplicated` deep-copies collection trees, remaps RNA and IDProperty pointers inside the copy, inserts after original, and rolls back on fault."""
    parent = settled(rasm.blender.scene.created(Some(scene.collection), "RootCol"))
    child = settled(rasm.blender.scene.created(Some(parent), "SubCol"))
    mesh = bpy.data.meshes.new("DupMesh")
    a = bpy.data.objects.new("ObjA", mesh)
    b = bpy.data.objects.new("ObjB", None)
    b.parent = a
    a["linked_peer"] = b
    parent.objects.link(a)
    child.objects.link(b)

    copied = settled(rasm.blender.scene.duplicated(parent, scene.collection, frozenset({bpy.types.Mesh})))
    (copied_a,) = copied.objects
    (copied_child,) = copied.children
    (copied_b,) = copied_child.objects
    assert copied_a != a
    assert copied_a.data != mesh
    assert copied_b.parent == copied_a
    assert copied_a["linked_peer"] == copied_b

    detached = settled(rasm.blender.scene.created(NOTHING, "DetachedCol"))
    count_before = len(bpy.data.collections)
    refused(rasm.blender.scene.duplicated(detached, scene.collection, frozenset()), Reason.ABSENT)
    assert len(bpy.data.collections) == count_before

    inst = settled(rasm.blender.scene.instanced(copied, scene.collection, "CopiedInst"))
    assert inst.instance_type == "COLLECTION"
    assert inst.instance_collection == copied

    grp = settled(rasm.blender.scene.grouped(a, scene, "WrappedA"))
    assert a in grp.objects.values()
    assert settled(rasm.blender.scene.ungrouped(grp)) == 1
    assert settled(rasm.blender.scene.deleted(copied)) >= 2
    assert settled(rasm.blender.scene.active_editable(scene.view_layers[0])) == scene.collection


def test_cameras_widened_framed_and_subdivision_levels(registered: Registered, call_op: CallOp, scene: bpy.types.Scene) -> None:
    """`widened` preserves center on PERSP/ORTHO and returns `NOTHING` on PANO; `framed` fits clip planes; `subdivision_levels` updates Subsurf modifiers."""
    persp = bpy.data.cameras.new("PerspCam")
    persp.sensor_width = 36.0
    persp.shift_x = 0.2
    persp.shift_y = -0.1
    snap_p = widened(persp, 2.0)
    assert snap_p.is_some()
    settled(snap_p.value.apply(persp).outcome)
    assert persp.sensor_width == pytest.approx(72.0)
    assert persp.shift_x == pytest.approx(0.1)
    assert persp.shift_y == pytest.approx(-0.05)

    ortho = bpy.data.cameras.new("OrthoCam")
    ortho.type = "ORTHO"
    ortho.ortho_scale = 5.0
    snap_o = widened(ortho, 1.5)
    assert snap_o.is_some()
    settled(snap_o.value.apply(ortho).outcome)
    assert ortho.ortho_scale == pytest.approx(7.5)

    pano = bpy.data.cameras.new("PanoCam")
    pano.type = "PANO"
    assert widened(pano, 1.2) == NOTHING

    cam_obj = bpy.data.objects.new("FitCam", persp)
    scene.collection.objects.link(cam_obj)
    scene.camera = cam_obj
    assert camera_type("PERSP").holds(bpy.context) is True
    assert camera_type("ORTHO").holds(bpy.context) is False

    depsgraph = bpy.context.evaluated_depsgraph_get()
    pts = numpy.array([[-1.0, 0.0, -1.0], [1.0, 0.0, 1.0], [0.0, 2.0, 0.0]], dtype=numpy.float32)
    settled(framed(cam_obj, pts, depsgraph))
    assert persp.clip_start > 0.0
    assert persp.clip_end > persp.clip_start
    refused(framed(cam_obj, numpy.array([[0.0, 0.0, 0.0]], dtype=numpy.float32), depsgraph), Reason.OUTSIDE)
    refused(framed(cam_obj, numpy.array([[numpy.nan, 0.0, 0.0], [1.0, 0.0, 0.0]], dtype=numpy.float32), depsgraph), Reason.OUTSIDE)

    active = registered((rasm.blender.scene.subdivision_levels,))
    mesh = bpy.data.meshes.new("SubMesh")
    obj = bpy.data.objects.new("SubObj", mesh)
    scene.collection.objects.link(obj)
    mod = obj.modifiers.new(name="Sub", type="SUBSURF")
    assert isinstance(mod, bpy.types.SubsurfModifier)
    mod.levels = 1
    mod.render_levels = 2
    obj.select_set(state=True)
    settled(call_op(active, rasm.blender.scene.subdivision_levels.key, {"levels": 3, "render_levels": 4, "scope": "Selection"}))
    assert (mod.levels, mod.render_levels) == (3, 4)


def test_lights_solo_bulk_groups_split_and_sun_study(registered: Registered, call_op: CallOp, scene: bpy.types.Scene) -> None:
    """`light_solo`/`light_unsolo` restore prior visibility, `light_bulk` scales power, `light_split`/`light_unsplit` manage per-lobe children, and `sun_place`/`sun_remove` key a multi-frame study."""
    solo_att = Attachment(key="solo", form=rasm.blender.scene.Solo, owner=bpy.types.Object)
    sun_att = Attachment(key="sun", form=rasm.blender.scene.SunSetup, owner=bpy.types.Scene)
    active = registered((
        solo_att,
        sun_att,
        rasm.blender.scene.light_solo,
        rasm.blender.scene.light_unsolo,
        rasm.blender.scene.light_bulk,
        rasm.blender.scene.light_groups_assign,
        rasm.blender.scene.light_split,
        rasm.blender.scene.light_split_toggle,
        rasm.blender.scene.light_unsplit,
        rasm.blender.scene.sun_place,
        rasm.blender.scene.sun_remove,
    ))

    settled(written(scene.render, ("engine",), "CYCLES"))
    l1_data = bpy.data.lights.new("KeyLight", "AREA")
    assert isinstance(l1_data, bpy.types.AreaLight)
    l1_data.energy = 100.0
    l2_data = bpy.data.lights.new("FillLight", "POINT")
    assert isinstance(l2_data, bpy.types.PointLight)
    l2_data.energy = 40.0
    l1 = bpy.data.objects.new("KeyLight", l1_data)
    l2 = bpy.data.objects.new("FillLight", l2_data)
    l2.hide_render = True
    scene.collection.objects.link(l1)
    scene.collection.objects.link(l2)

    view_layer = scene.view_layers[0]
    view_layer.objects.active = l1
    l1.select_set(state=True)

    settled(call_op(active, rasm.blender.scene.light_solo.key, {}))
    assert (l1.hide_render, l2.hide_render, l2.hide_viewport) == (False, True, True)
    settled(call_op(active, rasm.blender.scene.light_unsolo.key, {}))
    assert (l2.hide_render, l2.hide_viewport) == (True, False)

    settled(call_op(active, rasm.blender.scene.light_bulk.key, {"factor": 2.0, "use_temperature": True, "temperature": 5500.0}))
    assert (l1_data.energy, l2_data.energy) == pytest.approx((200.0, 80.0))
    assert l1_data.use_temperature
    assert l1_data.temperature == pytest.approx(5500.0)

    settled(call_op(active, rasm.blender.scene.light_groups_assign.key, {"lights": "PerEmitter"}))
    assert l1.lightgroup == "KeyLight"

    settled(call_op(active, rasm.blender.scene.light_split.key, {"lobes": {"visible_diffuse", "visible_glossy"}}))
    assert l1.hide_render
    children = [obj for obj in scene.objects if obj.parent == l1]
    assert {child.lightgroup for child in children} == {"KeyLight_diffuse visibility", "KeyLight_glossy visibility"}

    settled(call_op(active, rasm.blender.scene.light_split_toggle.key, {}))
    assert l1.hide_get(view_layer=view_layer)
    assert not any(child.hide_get(view_layer=view_layer) for child in children)
    l1.hide_set(state=False, view_layer=view_layer)
    l1.select_set(state=True)
    settled(call_op(active, rasm.blender.scene.light_unsplit.key, {}))
    assert not scene.objects[l1.name].hide_render
    assert not any(obj.parent == l1 for obj in scene.objects)

    sun_cfg = settled(sun_att.read(active, scene))
    sun_cfg.latitude = 0.65
    sun_cfg.longitude = -1.5
    sun_cfg.timing = "DAY"
    sun_cfg.frames = 3
    sun_cfg.minutes = 60
    settled(call_op(active, rasm.blender.scene.sun_place.key, {}))
    assert scene.frame_end == scene.frame_start + 2
    sun_objs = [obj for obj in scene.objects if isinstance(obj.data, bpy.types.SunLight)]
    assert len(sun_objs) == 1
    assert sun_objs[0].animation_data is not None
    settled(call_op(active, rasm.blender.scene.sun_remove.key, {}))
    assert not any(isinstance(obj.data, bpy.types.SunLight) for obj in scene.objects)
