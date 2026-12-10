"""Scene collections (`duplicated`, `grouped`, `ungrouped`, `deleted`, `instanced`), cameras (`widened`, `framed`), modifiers (`subdivision_levels`), and lights (`light_solo`, `light_bulk`, `light_groups_assign`, `light_split`/`light_unsplit`, `sun_place`/`sun_remove`)."""

import bpy
from expression import NOTHING, Some
import numpy as np
import pytest
from rasm_blender_testing.plugin import Registered

from rasm_extension.commands.operators import called
from rasm_extension.data import Identity
from rasm_extension.scene import (
    active_editable,
    created,
    deleted,
    duplicated,
    grouped,
    instanced,
    light_bulk,
    light_groups_assign,
    light_solo,
    light_split,
    light_split_toggle,
    light_unsolo,
    light_unsplit,
    Solo,
    subdivision_levels,
    sun_place,
    sun_remove,
    SunSetup,
    ungrouped,
)
from rasm_extension.scene.cameras import camera_type, framed, widened
from rasm_extension.settings import Attachment
from rasm_records import Reason
from rasm_testing import refused, settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _op(active: Identity, key: str) -> object:
    return getattr(getattr(bpy.ops, active.manifest.id), key)


def test_collections_duplicated_remaps_pointers_preserves_order_and_rolls_back(scene: bpy.types.Scene) -> None:
    """`duplicated` deep-copies collection trees, remaps RNA and IDProperty pointers inside the copy, inserts after original, and rolls back on fault."""
    parent = settled(created(Some(scene.collection), "RootCol"))
    child = settled(created(Some(parent), "SubCol"))
    mesh = bpy.data.meshes.new("DupMesh")
    a = bpy.data.objects.new("ObjA", mesh)
    b = bpy.data.objects.new("ObjB", None)
    b.parent = a
    a["linked_peer"] = b
    parent.objects.link(a)
    child.objects.link(b)

    copied = settled(duplicated(parent, scene.collection, frozenset({bpy.types.Mesh})))
    assert copied != parent
    assert len(copied.objects) == 1
    assert len(copied.children) == 1
    copied_a = copied.objects[0]
    copied_b = copied.children[0].objects[0]
    assert copied_a != a
    assert copied_a.data != mesh
    assert copied_b.parent == copied_a
    assert copied_a["linked_peer"] == copied_b

    detached = settled(created(NOTHING, "DetachedCol"))
    count_before = len(bpy.data.collections)
    refused(duplicated(detached, scene.collection, frozenset()), Reason.ABSENT)
    assert len(bpy.data.collections) == count_before

    inst = settled(instanced(copied, scene.collection, "CopiedInst"))
    assert inst.instance_type == "COLLECTION"
    assert inst.instance_collection == copied

    grp = settled(grouped(a, scene, "WrappedA"))
    assert a in grp.objects.values()
    assert settled(ungrouped(grp)) == 1
    assert settled(deleted(copied)) >= 2
    assert settled(active_editable(scene.view_layers[0])) == scene.collection


def test_cameras_widened_framed_and_subdivision_levels(registered: Registered, scene: bpy.types.Scene) -> None:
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
    pts = np.array([[-1.0, 0.0, -1.0], [1.0, 0.0, 1.0], [0.0, 2.0, 0.0]], dtype=np.float32)
    settled(framed(cam_obj, pts, depsgraph))
    assert persp.clip_start > 0.0
    assert persp.clip_end > persp.clip_start
    refused(framed(cam_obj, np.array([[0.0, 0.0, 0.0]], dtype=np.float32), depsgraph), Reason.OUTSIDE)
    refused(framed(cam_obj, np.array([[np.nan, 0.0, 0.0], [1.0, 0.0, 0.0]], dtype=np.float32), depsgraph), Reason.OUTSIDE)

    active = registered((subdivision_levels,))
    mesh = bpy.data.meshes.new("SubMesh")
    obj = bpy.data.objects.new("SubObj", mesh)
    scene.collection.objects.link(obj)
    mod = obj.modifiers.new(name="Sub", type="SUBSURF")
    mod.levels = 1
    mod.render_levels = 2
    obj.select_set(state=True)
    assert settled(called(_op(active, subdivision_levels.key), {"levels": 3, "render_levels": 4, "scope": "Selection"})) == frozenset({"FINISHED"})  # type: ignore[arg-type]
    assert mod.levels == 3
    assert mod.render_levels == 4


def test_lights_solo_bulk_groups_split_and_sun_study(registered: Registered, scene: bpy.types.Scene) -> None:
    """`light_solo`/`light_unsolo` restore prior visibility, `light_bulk` scales power, `light_split`/`light_unsplit` manage per-lobe children, and `sun_place`/`sun_remove` key a multi-frame study."""
    solo_att = Attachment(key="solo", form=Solo, owner=bpy.types.Object)
    sun_att = Attachment(key="sun", form=SunSetup, owner=bpy.types.Scene)
    active = registered((solo_att, sun_att, light_solo, light_unsolo, light_bulk, light_groups_assign, light_split, light_split_toggle, light_unsplit, sun_place, sun_remove))

    scene.render.engine = "CYCLES"
    l1_data = bpy.data.lights.new("KeyLight", "AREA")
    l1_data.energy = 100.0
    l2_data = bpy.data.lights.new("FillLight", "POINT")
    l2_data.energy = 40.0
    l1 = bpy.data.objects.new("KeyLight", l1_data)
    l2 = bpy.data.objects.new("FillLight", l2_data)
    l2.hide_render = True
    scene.collection.objects.link(l1)
    scene.collection.objects.link(l2)

    view_layer = scene.view_layers[0]
    view_layer.objects.active = l1
    l1.select_set(state=True)

    assert settled(called(_op(active, light_solo.key), {})) == frozenset({"FINISHED"})  # type: ignore[arg-type]
    assert l1.hide_render is False
    assert l2.hide_render is True
    assert l2.hide_viewport is True
    assert settled(called(_op(active, light_unsolo.key), {})) == frozenset({"FINISHED"})  # type: ignore[arg-type]
    assert l2.hide_render is True
    assert l2.hide_viewport is False

    assert settled(called(_op(active, light_bulk.key), {"factor": 2.0, "use_temperature": True, "temperature": 5500.0})) == frozenset({"FINISHED"})  # type: ignore[arg-type]
    assert l1_data.energy == pytest.approx(200.0)
    assert l2_data.energy == pytest.approx(80.0)
    assert l1_data.use_temperature is True
    assert l1_data.temperature == pytest.approx(5500.0)

    assert settled(called(_op(active, light_groups_assign.key), {"lights": "PerEmitter"})) == frozenset({"FINISHED"})  # type: ignore[arg-type]
    assert l1.lightgroup == "KeyLight"

    assert settled(called(_op(active, light_split.key), {"lobes": {"visible_diffuse", "visible_glossy"}})) == frozenset({"FINISHED"})  # type: ignore[arg-type]
    assert l1.hide_render is True
    children = [obj for obj in scene.objects if obj.parent == l1]
    assert len(children) == 2
    assert {child.lightgroup for child in children} == {f"KeyLight_{bpy.types.Object.bl_rna.properties[lobe].name.lower()}" for lobe in ("visible_diffuse", "visible_glossy")}

    assert settled(called(_op(active, light_split_toggle.key), {})) == frozenset({"FINISHED"})  # type: ignore[arg-type]
    assert l1.hide_get(view_layer=view_layer) is True
    assert all(child.hide_get(view_layer=view_layer) is False for child in children)
    l1.hide_set(state=False, view_layer=view_layer)
    l1.select_set(state=True)
    assert settled(called(_op(active, light_unsplit.key), {})) == frozenset({"FINISHED"})  # type: ignore[arg-type]
    assert l1.hide_render is False
    assert not any(obj.parent == l1 for obj in scene.objects)

    sun_cfg = settled(sun_att.read(active, scene))
    sun_cfg.latitude = 0.65
    sun_cfg.longitude = -1.5
    sun_cfg.timing = "DAY"
    sun_cfg.frames = 3
    sun_cfg.minutes = 60
    assert settled(called(_op(active, sun_place.key), {})) == frozenset({"FINISHED"})  # type: ignore[arg-type]
    assert scene.frame_end == scene.frame_start + 2
    sun_objs = [obj for obj in scene.objects if isinstance(obj.data, bpy.types.SunLight)]
    assert len(sun_objs) == 1
    assert sun_objs[0].animation_data is not None
    assert settled(called(_op(active, sun_remove.key), {})) == frozenset({"FINISHED"})  # type: ignore[arg-type]
    assert not any(isinstance(obj.data, bpy.types.SunLight) for obj in scene.objects)
