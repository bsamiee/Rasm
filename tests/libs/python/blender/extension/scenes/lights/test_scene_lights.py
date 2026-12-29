"""Light linking across receivers, the commands over a scene's lights, and the path of its sun."""

from contextlib import ExitStack
import math

import bpy
from mathutils import Vector
import numpy
import pytest

from rasm.addons.operators.operator import OperatorType
from rasm.blender_host.addons import Registered
from rasm.datablocks.operators import call_operator, OperatorValue
from rasm.datablocks.rna.writes import write
from rasm.lights.linking import link_light, RECEIVERS
from rasm.lights.panels.groups import light_groups_assign, light_split, light_split_toggle, light_unsplit
from rasm.lights.panels.lists import light_bulk, light_solo, light_unsolo
from rasm.lights.panels.world import sun_place, sun_remove, SUN_SETTINGS
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_receiver_states_preserve_mixed_members_and_restore_on_scope_exit(scene: bpy.types.Scene) -> None:
    """Restore the original include and exclude states of every receiver."""
    emitter = bpy.data.objects.new("Lamp", bpy.data.lights.new("Lamp", "AREA"))
    subject, bounce = (bpy.data.objects.new(name, None) for name in ("Subject", "Bounce"))
    flag = bpy.data.collections.new("Flag")
    scene.collection.children.link(flag)
    for item in (emitter, subject, bounce):
        scene.collection.objects.link(item)
    receivers = settled(link_light(emitter, RECEIVERS, (subject,), emitter, "studio"))

    def states() -> tuple[dict[bpy.types.Object, str], dict[bpy.types.Collection, str]]:
        assert emitter.light_linking.receiver_collection == receivers
        objects = zip(receivers.objects, receivers.collection_objects, strict=True)
        children = zip(receivers.children, receivers.collection_children, strict=True)
        return {member: entry.light_linking.link_state for member, entry in objects}, {member: entry.light_linking.link_state for member, entry in children}

    with ExitStack() as restore:
        settled(link_light(emitter, RECEIVERS, {subject: "EXCLUDE", bounce: "INCLUDE", flag: "INCLUDE"}, emitter, "studio", scope=restore))
        assert states() == ({subject: "EXCLUDE", bounce: "INCLUDE"}, {flag: "INCLUDE"})
    assert states() == ({subject: "INCLUDE"}, {})


def test_lights_solo_bulk_groups_and_split(registered: Registered, scene: bpy.types.Scene) -> None:
    """Restore prior visibility after a solo, scale power, name a group for each light, and stand a child in for each kind of ray of a split one until it is whole again."""
    addon = registered((light_solo, light_unsolo, light_bulk, light_groups_assign, light_split, light_split_toggle, light_unsplit))
    settled(write(scene.render, {"engine": "CYCLES"}))
    key_light, fill_light = bpy.data.lights.new("KeyLight", "AREA"), bpy.data.lights.new("FillLight", "POINT")
    assert isinstance(key_light, bpy.types.AreaLight)
    assert isinstance(fill_light, bpy.types.PointLight)
    key_light.energy, fill_light.energy = 100.0, 40.0
    key, fill = bpy.data.objects.new("KeyLight", key_light), bpy.data.objects.new("FillLight", fill_light)
    fill.hide_render = True
    for item in (key, fill):
        scene.collection.objects.link(item)
    view_layer = scene.view_layers[0]
    view_layer.objects.active = key
    key.select_set(state=True)

    def run(command: OperatorType, /, **properties: OperatorValue | set[str]) -> None:
        settled(call_operator(command.idname(addon), properties))

    run(light_solo)
    assert (key.hide_render, fill.hide_render, fill.hide_viewport) == (False, True, True)
    run(light_unsolo)
    assert (fill.hide_render, fill.hide_viewport) == (True, False)

    run(light_bulk, factor=2.0, use_temperature=True, temperature=5500.0)
    assert (key_light.energy, fill_light.energy) == pytest.approx((200.0, 80.0))
    assert key_light.use_temperature
    assert key_light.temperature == pytest.approx(5500.0)

    run(light_groups_assign, lights="PER_EMITTER")
    assert key.lightgroup == key.name

    run(light_split, lobes={"visible_diffuse", "visible_glossy"})
    assert key.hide_render
    children = [item for item in scene.objects if item.parent == key]
    assert sorted(child.lightgroup for child in children) == ["KeyLight_diffuse visibility", "KeyLight_glossy visibility"]

    run(light_split_toggle)
    assert key.hide_get(view_layer=view_layer)
    assert not any(child.hide_get(view_layer=view_layer) for child in children)
    key.hide_set(state=False, view_layer=view_layer)
    key.select_set(state=True)
    run(light_unsplit)
    assert not key.hide_render
    assert set(scene.objects) == {key, fill}


def test_sun_study_keys_one_sun_from_east_to_west_and_removes_it(registered: Registered, scene: bpy.types.Scene) -> None:
    """At the equinox on the equator, 45 degrees west of the clock's meridian, light falls from halfway up the east at noon, from overhead three hours later and from halfway down the west after three more."""
    addon = registered((SUN_SETTINGS, sun_place, sun_remove))
    settings = settled(SUN_SETTINGS.read(addon, scene))
    settings.longitude, settings.month, settings.day = -math.pi / 4.0, 3, 20
    settings.timing, settings.frames, settings.minutes = "DAY", 3, 180

    settled(call_operator(sun_place.idname(addon), {}))

    assert scene.frame_end == scene.frame_start + 2
    (sun,) = (item for item in scene.objects if isinstance(item.data, bpy.types.SunLight))
    depsgraph = bpy.context.evaluated_depsgraph_get()

    def direction(frame: int) -> tuple[float, ...]:
        scene.frame_set(frame)
        return (sun.evaluated_get(depsgraph).matrix_world.to_3x3() @ Vector((0.0, 0.0, 1.0))).to_tuple()

    sources = tuple(map(direction, range(scene.frame_start, scene.frame_end + 1)))
    half = math.sqrt(0.5)
    numpy.testing.assert_allclose(sources, [(half, 0.0, half), (0.0, 0.0, 1.0), (-half, 0.0, half)], atol=0.04)

    settled(call_operator(sun_remove.idname(addon), {}))
    assert not scene.objects
