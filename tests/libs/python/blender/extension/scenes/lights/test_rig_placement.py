"""Rigs placed from values in a file no add-on is registered in, and the light Cycles brings from them."""

import math
from pathlib import Path

import bpy
from mathutils import Vector
import numpy
import pytest

from rasm.blender_host.pixels import read_exr
from rasm.blender_host.scenes import use_cycles
from rasm.lighting_design.rigs.emitters import AmbientLight, Angle, Area, Card, Light, LightRole, Spot, Sun
from rasm.lighting_design.rigs.placement import Rig
from rasm.lights.placement import place_rig, remove_rig
from rasm.testing.outcomes import settled

# --- [VALUES] ---------------------------------------------------------------------------

GRAY = 0.18
OVERHEAD = Angle(elevation=math.pi / 2.0)
SQUARE_ACROSS_60_DEGREES = 4.0 / math.pi * math.sin(math.pi / 6.0) * math.atan(math.sin(math.pi / 6.0))

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def gray_card(camera_scene: bpy.types.Scene) -> bpy.types.Object:
    """Lay a gray card face up in the middle of the scene, under a camera that sees its middle alone."""
    material = bpy.data.materials.new("Gray")
    tree = material.node_tree
    assert tree is not None
    tree.nodes.clear()
    diffuse, output = (tree.nodes.new(kind.__name__) for kind in (bpy.types.ShaderNodeBsdfDiffuse, bpy.types.ShaderNodeOutputMaterial))
    color = diffuse.inputs["Color"]
    assert isinstance(color, bpy.types.NodeSocketColor)
    color.default_value = (GRAY, GRAY, GRAY, 1.0)
    tree.links.new(diffuse.outputs[0], output.inputs["Surface"])
    mesh = bpy.data.meshes.new("Gray")
    mesh.from_pydata(((-0.01, -0.01, 0.0), (0.01, -0.01, 0.0), (0.01, 0.01, 0.0), (-0.01, 0.01, 0.0)), (), ((0, 1, 2, 3),))
    mesh.materials.append(material)
    card = bpy.data.objects.new("Gray", mesh)
    camera_scene.collection.objects.link(card)
    camera = camera_scene.camera
    assert camera is not None
    assert isinstance(camera.data, bpy.types.Camera)
    camera.data.type, camera.data.ortho_scale = "ORTHO", 0.004
    camera.location.z = 1.0
    return card


# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.parametrize(
    "rig, white",
    [
        pytest.param(Rig(lights=(Light(emitter=Sun(), elevation=math.radians(80.0), size=math.radians(0.53)),)), 1.0, id="high sun"),
        pytest.param(Rig(lights=(Light(emitter=Sun(), azimuth=2.0, elevation=math.radians(10.0), size=math.radians(2.0)),)), 1.0, id="raking sun"),
        pytest.param(
            Rig(
                lights=(
                    Light(emitter=Sun(), azimuth=2.0, elevation=math.radians(50.0), size=math.radians(40.0), stops=math.log2(0.5)),
                    Light(emitter=Sun(), azimuth=-1.0, elevation=math.radians(35.0), size=math.radians(40.0), stops=math.log2(0.3)),
                ),
                ambient=AmbientLight(stops=math.log2(0.2)),
            ),
            1.0,
            id="two wide lamps and a sky",
        ),
        pytest.param(Rig(lights=(Light(emitter=Area(shape="RECTANGLE", aspect=2.0), azimuth=1.0, elevation=math.radians(50.0), size=math.radians(40.0)),)), 1.0, id="panel"),
        pytest.param(
            Rig(lights=(Light(emitter=Area(shape="RECTANGLE", aspect=0.25, edge=0.35, fade=0.25), azimuth=1.0, elevation=math.radians(70.0), size=math.radians(10.0)),)), 1.0, id="fading strip"
        ),
        pytest.param(Rig(lights=(Light(emitter=Spot(), azimuth=1.0, elevation=math.radians(50.0), size=math.radians(5.0), normalize=False),)), 1.0, id="spot"),
        pytest.param(Rig(lights=(), ambient=AmbientLight()), 1.0, id="sky"),
        pytest.param(Rig(lights=(), ambient=AmbientLight(), cards=(Card(elevation=math.pi / 2.0, size=math.radians(60.0)),)), 1.0 - SQUARE_ACROSS_60_DEGREES, id="sky behind a flag"),
    ],
)
def test_a_level_gray_card_shows_the_stated_light_under_any_rig(rig: Rig, white: float, gray_card: bpy.types.Object, camera_scene: bpy.types.Scene, tmp_path: Path) -> None:
    """Put the stated lux on a card facing up from lamps at any angle, size and distance, and hide a flag between card and camera from the camera alone."""
    assert gray_card.name in camera_scene.objects
    metered = Rig(illuminance=2000.0, meter=OVERHEAD, lights=rig.lights, ambient=rig.ambient, cards=rig.cards)
    use_cycles(camera_scene, samples=256, resolution=(8, 8), film_transparent=False)
    image = camera_scene.render.image_settings
    image.media_type = "IMAGE"
    image.file_format, image.color_depth = "OPEN_EXR", "32"
    camera_scene.render.filepath = str(tmp_path / "card.exr")

    settled(place_rig(camera_scene, metered, namespace="studio", radius=0.1))
    assert bpy.ops.render.render(write_still=True) == {"FINISHED"}

    shown = read_exr(tmp_path / "card.exr")[..., :3].mean((0, 1)) * 2.0**metered.exposure / GRAY
    numpy.testing.assert_allclose(shown, white, rtol=0.03)


def test_a_later_call_changes_the_rig_that_stands_there(scene: bpy.types.Scene) -> None:
    """Keep each lamp's object through a turn and a change of kind, take away what the next rig lacks, and leave the file as it was once the rig is removed."""
    home = bpy.data.worlds.new("Home")
    home.use_fake_user = True
    scene.world = home
    stores = (bpy.data.objects, bpy.data.collections, bpy.data.lights, bpy.data.meshes, bpy.data.materials, bpy.data.worlds)
    before = tuple(map(len, stores))
    key = Light(azimuth=0.5, elevation=0.5)
    first = Rig(lights=(key, Light(role=LightRole.FILL, azimuth=-0.5)), ambient=AmbientLight(), cards=(Card(),))

    lamp, _ = settled(place_rig(scene, first, namespace="studio", radius=1.0)).lights
    placed = {item.name for item in scene.objects}
    assert scene.world != home
    for turn in (0.4, 0.8):
        assert settled(place_rig(scene, first.turned(turn), namespace="studio", radius=1.0)).lights[0] == lamp
    assert {item.name for item in scene.objects} == placed
    scene.view_layers[0].update()
    right, up, back = key.turned(0.8).direction
    assert lamp.matrix_world.translation.normalized()[:] == pytest.approx((right, -back, up), abs=1e-6)
    assert (lamp.matrix_world.to_3x3() @ Vector((0.0, 0.0, 1.0)))[:] == pytest.approx((right, -back, up), abs=1e-6)

    sun = Rig(lights=(Light(emitter=Sun(), elevation=0.5),))
    assert settled(place_rig(scene, sun, namespace="studio", radius=1.0)).lights == (lamp,)
    assert isinstance(lamp.data, bpy.types.SunLight)
    assert scene.world == home

    settled(remove_rig(scene, namespace="studio"))
    assert tuple(map(len, stores)) == before


def test_a_rig_is_measured_around_its_target_and_lights_it_alone_on_request(scene: bpy.types.Scene) -> None:
    """Stand the lamp out from the middle of an object by the reach of its corners, and let it reach everything again once no receiver is named."""
    mesh = bpy.data.meshes.new("Box")
    mesh.from_pydata([(x, y, z) for x in (2.0, 4.0) for y in (-1.0, 1.0) for z in (0.0, 2.0)], (), ())
    box = bpy.data.objects.new("Box", mesh)
    scene.collection.objects.link(box)
    rig = Rig(distance=3.0, lights=(Light(azimuth=0.5, elevation=0.5),))

    standing = settled(place_rig(scene, rig, namespace="studio", target=box, receivers=(box,)))
    (lamp,) = standing.lights
    scene.view_layers[0].update()
    right, up, back = rig.lights[0].direction
    away = 3.0 * math.sqrt(3.0)
    assert standing.center.matrix_world.translation[:] == pytest.approx((3.0, 0.0, 1.0), abs=1e-5)
    assert lamp.matrix_world.translation[:] == pytest.approx((3.0 + away * right, -away * back, 1.0 + away * up), abs=1e-5)
    receivers = lamp.light_linking.receiver_collection
    assert receivers is not None
    assert tuple(receivers.objects) == (box,)

    assert settled(place_rig(scene, rig, namespace="studio", target=box)).lights == (lamp,)
    assert lamp.light_linking.receiver_collection is None


def test_skies_of_two_rigs_lie_over_one_another_and_over_the_scene_world(scene: bpy.types.Scene) -> None:
    """Keep a rig's sky while another rig without one is placed, and show what is left whichever rig goes first."""
    home = bpy.data.worlds.new("Home")
    home.use_fake_user = True
    scene.world = home
    first, second = (bpy.data.objects.new(name, None) for name in ("First", "Second"))
    for item in (first, second):
        scene.collection.objects.link(item)
    lit, dark = Rig(ambient=AmbientLight()), Rig()

    settled(place_rig(scene, lit, namespace="studio", target=first, radius=1.0))
    sky = scene.world
    settled(place_rig(scene, dark, namespace="studio", target=second, radius=1.0))
    assert scene.world == sky

    settled(place_rig(scene, lit, namespace="studio", target=second, radius=1.0))
    over = scene.world
    assert over not in {sky, home}
    settled(remove_rig(scene, namespace="studio", target=first))
    assert scene.world == over
    settled(remove_rig(scene, namespace="studio", target=second))
    assert scene.world == home
    assert tuple(bpy.data.worlds) == (home,)
