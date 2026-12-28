"""Camera framing and native light operators."""

import bpy
from bpy_extras.object_utils import world_to_camera_view
from expression import NOTHING
from mathutils import Vector
import msgspec
import numpy
import pytest

from rasm.addons.addon import Addon
from rasm.addons.panels import EditorRegion
from rasm.blender_host.addons import Registered
from rasm.blender_host.windows import drawn_texts, Window
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.rna.writes import write
from rasm.lights.panels.groups import light_groups_assign, light_split, light_split_toggle, light_unsplit
from rasm.lights.panels.lists import light_bulk, light_solo, light_unsolo, LightList
from rasm.lights.panels.world import sun_place, sun_remove, SUN_SETTINGS
from rasm.records.faults import Reason
from rasm.render.cameras.framing import framed, widened
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_cameras_widened_and_framed(scene: bpy.types.Scene) -> None:
    """`widened` preserves center on PERSP/ORTHO and returns `NOTHING` on PANO; `framed` fits clip planes."""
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

    depsgraph = bpy.context.evaluated_depsgraph_get()
    pts = numpy.array([[-1.0, 0.0, -1.0], [1.0, 0.0, 1.0], [0.0, 2.0, 0.0]], dtype=numpy.float32)
    settled(framed(cam_obj, pts, depsgraph))
    evaluated = cam_obj.evaluated_get(depsgraph)
    depths = tuple(world_to_camera_view(scene, evaluated, Vector(point.tolist())).z for point in pts)
    assert persp.clip_start <= min(depths) < max(depths) <= persp.clip_end
    assert (persp.clip_start, persp.clip_end) == pytest.approx((min(depths), max(depths)), abs=1e-5)
    refused(framed(cam_obj, numpy.array([[0.0, 0.0, 0.0]], dtype=numpy.float32), depsgraph), Reason.OUTSIDE)
    refused(framed(cam_obj, numpy.array([[numpy.nan, 0.0, 0.0], [1.0, 0.0, 0.0]], dtype=numpy.float32), depsgraph), Reason.OUTSIDE)


def test_lights_solo_bulk_groups_split_and_sun_study(registered: Registered, scene: bpy.types.Scene) -> None:
    """`light_solo`/`light_unsolo` restore prior visibility, `light_bulk` scales power, `light_split`/`light_unsplit` manage per-lobe children, and `sun_place`/`sun_remove` key a multi-frame study."""
    active = registered((SUN_SETTINGS, light_solo, light_unsolo, light_bulk, light_groups_assign, light_split, light_split_toggle, light_unsplit, sun_place, sun_remove))

    settled(write(scene.render, {"engine": "CYCLES"}))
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

    settled(call_operator(active.name(bpy.types.Operator, light_solo.key), {}))
    assert (l1.hide_render, l2.hide_render, l2.hide_viewport) == (False, True, True)
    settled(call_operator(active.name(bpy.types.Operator, light_unsolo.key), {}))
    assert (l2.hide_render, l2.hide_viewport) == (True, False)

    settled(call_operator(active.name(bpy.types.Operator, light_bulk.key), {"factor": 2.0, "use_temperature": True, "temperature": 5500.0}))
    assert (l1_data.energy, l2_data.energy) == pytest.approx((200.0, 80.0))
    assert l1_data.use_temperature
    assert l1_data.temperature == pytest.approx(5500.0)

    settled(call_operator(active.name(bpy.types.Operator, light_groups_assign.key), {"lights": "PerEmitter"}))
    assert l1.lightgroup == l1.name

    settled(call_operator(active.name(bpy.types.Operator, light_split.key), {"lobes": {"visible_diffuse", "visible_glossy"}}))
    assert l1.hide_render
    children = [obj for obj in scene.objects if obj.parent == l1]
    assert {child.lightgroup for child in children} == {"KeyLight_diffuse visibility", "KeyLight_glossy visibility"}

    settled(call_operator(active.name(bpy.types.Operator, light_split_toggle.key), {}))
    assert l1.hide_get(view_layer=view_layer)
    assert not any(child.hide_get(view_layer=view_layer) for child in children)
    l1.hide_set(state=False, view_layer=view_layer)
    l1.select_set(state=True)
    settled(call_operator(active.name(bpy.types.Operator, light_unsplit.key), {}))
    assert not scene.objects[l1.name].hide_render
    assert not any(obj.parent == l1 for obj in scene.objects)

    sun_cfg = settled(SUN_SETTINGS.read(active, scene))
    sun_cfg.latitude = 0.65
    sun_cfg.longitude = -1.5
    sun_cfg.timing = "DAY"
    sun_cfg.frames = 3
    sun_cfg.minutes = 60
    settled(call_operator(active.name(bpy.types.Operator, sun_place.key), {}))
    assert scene.frame_end == scene.frame_start + 2
    sun_objs = [obj for obj in scene.objects if isinstance(obj.data, bpy.types.SunLight)]
    assert len(sun_objs) == 1
    sun = sun_objs[0]
    depsgraph = bpy.context.evaluated_depsgraph_get()
    directions = set()
    for frame in range(scene.frame_start, scene.frame_end + 1):
        scene.frame_set(frame)
        directions.add((sun.evaluated_get(depsgraph).matrix_world.to_3x3() @ Vector((0.0, 0.0, -1.0))).to_tuple())
    assert len(directions) == 3
    settled(call_operator(active.name(bpy.types.Operator, sun_remove.key), {}))
    assert not any(isinstance(obj.data, bpy.types.SunLight) for obj in scene.objects)


def test_light_list_follows_lights_added_and_removed(registered: Registered, window: Window, scene: bpy.types.Scene) -> None:
    """The list finds the emitters again after an object joins or leaves the scene, and shows no other object."""
    drawn: list[frozenset[str]] = []

    def read(layout: bpy.types.UILayout, _context: bpy.types.Context, _data: BpyStruct, _addon: Addon) -> None:
        drawn.append(frozenset(drawn_texts(layout)))

    def linked(name: str, data: bpy.types.Light | None) -> bpy.types.Object:
        placed = bpy.data.objects.new(name, data)
        scene.collection.objects.link(placed)
        return placed

    def shown() -> frozenset[str]:
        drawn.clear()
        window.sidebar("Probe")
        window.until(lambda: bool(drawn))
        return drawn[-1] & {"Key", "Rim", "Crate"}

    lights = LightList()
    panel = msgspec.structs.replace(lights.panel, at=(EditorRegion(space="VIEW_3D", category="Probe"),), default_closed=False, items=(*lights.panel.items, read))
    key, _ = linked("Key", bpy.data.lights.new("Key", "AREA")), linked("Crate", None)
    registered((lights, panel))
    assert shown() == {"Key"}
    linked("Rim", bpy.data.lights.new("Rim", "SPOT"))
    assert shown() == {"Key", "Rim"}
    bpy.data.objects.remove(key)
    assert shown() == {"Rim"}
