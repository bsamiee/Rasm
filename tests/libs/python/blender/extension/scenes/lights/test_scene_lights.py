"""What a light of a scene reaches, the commands and list over all of them, and the path of its sun."""

from collections.abc import Mapping
from contextlib import ExitStack
import datetime
import math

import bpy
from mathutils import Vector
import msgspec
import numpy

from rasm.addons.addon import Addon
from rasm.addons.panels import EditorRegion
from rasm.blender_host.addons import Registered
from rasm.blender_host.windows import drawn_texts, Window
from rasm.datablocks.operators import call_operator
from rasm.datablocks.rna.structs import BpyStruct
from rasm.datablocks.rna.writes import write
from rasm.lights.linking import link_light, RECEIVERS
from rasm.lights.panels.groups import light_split, light_unsplit
from rasm.lights.panels.lists import light_solo, light_unsolo, LightList
from rasm.lights.sun import place_sun, remove_sun, SolarStudy
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_receivers_a_person_chose_come_back_when_the_scope_closes(scene: bpy.types.Scene) -> None:
    """Exclude the object a lamp was limited to, and include another and a collection, then find the lamp limited as before."""
    emitter = bpy.data.objects.new("Lamp", bpy.data.lights.new("Lamp", "AREA"))
    subject, bounce = (bpy.data.objects.new(name, None) for name in ("Subject", "Bounce"))
    flag = bpy.data.collections.new("Flag")
    scene.collection.children.link(flag)
    for item in (emitter, subject, bounce):
        scene.collection.objects.link(item)
    receivers = settled(link_light(emitter, RECEIVERS, (subject,), emitter, "studio"))

    def states() -> Mapping[str, str]:
        assert emitter.light_linking.receiver_collection == receivers
        return {item.name: entry.light_linking.link_state for item, entry in zip(receivers.objects, receivers.collection_objects, strict=True)} | {
            child.name: entry.light_linking.link_state for child, entry in zip(receivers.children, receivers.collection_children, strict=True)
        }

    with ExitStack() as restore:
        settled(link_light(emitter, RECEIVERS, {subject: "EXCLUDE", bounce: "INCLUDE", flag: "INCLUDE"}, emitter, "studio", scope=restore))
        assert states() == {"Subject": "EXCLUDE", "Bounce": "INCLUDE", "Flag": "INCLUDE"}
    assert states() == {"Subject": "INCLUDE"}


def test_solo_and_split_give_every_light_back_as_it_was(registered: Registered, scene: bpy.types.Scene) -> None:
    """Return a light an artist had hidden as hidden after a solo, and render one light for each kind of ray in the place of a split one until it is whole again."""
    addon = registered((light_solo, light_unsolo, light_split, light_unsplit))
    settled(write(scene.render, {"engine": "CYCLES"}))
    key, fill = (bpy.data.objects.new(name, bpy.data.lights.new(name, "AREA")) for name in ("Key", "Fill"))
    for light in (key, fill):
        scene.collection.objects.link(light)
    fill.hide_render = True
    scene.view_layers[0].objects.active = key
    key.select_set(state=True)

    def run(command: str, /, **values: set[str]) -> None:
        settled(call_operator(addon.name(bpy.types.Operator, command), values))

    run(light_solo.key)
    assert (key.hide_render, fill.hide_render, fill.hide_viewport) == (False, True, True)
    run(light_unsolo.key)
    assert (key.hide_render, fill.hide_render, fill.hide_viewport) == (False, True, False)

    run(light_split.key, lobes={"visible_diffuse", "visible_glossy"})
    parts = [item for item in scene.objects if item.parent == key]
    assert key.hide_render
    assert sorted((part.visible_diffuse, part.visible_glossy, part.hide_render) for part in parts) == [(False, True, False), (True, False, False)]
    assert len({part.lightgroup for part in parts} - {""}) == 2
    run(light_unsplit.key)
    assert set(scene.objects) == {key, fill}
    assert not key.hide_render


def test_the_sun_of_a_study_crosses_the_sky_from_east_to_west(scene: bpy.types.Scene) -> None:
    """On the equator at the equinox, light falls from halfway up the east three hours before noon, from overhead at noon and from halfway down the west three hours after."""
    study = SolarStudy(start=datetime.datetime.fromisoformat("2000-03-20T09:00"), step=datetime.timedelta(hours=3), frames=3)

    sun = settled(place_sun(scene, study, namespace="studio"))

    depsgraph, sources = bpy.context.evaluated_depsgraph_get(), []
    for frame in range(scene.frame_start, scene.frame_end + 1):
        scene.frame_set(frame)
        sources.append((sun.evaluated_get(depsgraph).matrix_world.to_3x3() @ Vector((0.0, 0.0, 1.0))).to_tuple())
    half = math.sqrt(0.5)
    numpy.testing.assert_allclose(sources, [(half, 0.0, half), (0.0, 0.0, 1.0), (-half, 0.0, half)], atol=0.04)
    settled(remove_sun(scene, namespace="studio"))
    assert not scene.objects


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
