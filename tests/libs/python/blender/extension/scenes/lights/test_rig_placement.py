"""Rigs placed from values in a file no add-on is registered in, and the light Cycles brings from them."""

from copy import replace
import math
from pathlib import Path

import bpy
import numpy
from numpy.typing import NDArray
import pytest

from rasm.blender_host.pixels import read_exr
from rasm.blender_host.scenes import use_cycles
from rasm.lighting_design.rigs.emitters import Angle, Area, Card, Light, Spot, Sun
from rasm.lighting_design.rigs.placement import Rig
from rasm.lighting_design.rigs.skies import ClearSky, OvercastSky
from rasm.lights.placement import place_rig, remove_rig
from rasm.testing.outcomes import settled

# --- [VALUES] ---------------------------------------------------------------------------

CLEAR = ClearSky(sun=Angle(azimuth=1.0, elevation=math.radians(40.0)))
GRAY = 0.18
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
        pytest.param(
            Rig(
                lights=(
                    Light(emitter=Sun(), azimuth=2.0, elevation=math.radians(50.0), size=math.radians(40.0), stops=math.log2(0.5)),
                    Light(emitter=Sun(), azimuth=-1.0, elevation=math.radians(35.0), size=math.radians(40.0), stops=math.log2(0.3)),
                ),
                sky=OvercastSky(stops=math.log2(0.2)),
            ),
            1.0,
            id="two wide lamps and a sky",
        ),
        pytest.param(
            Rig(lights=(Light(emitter=Area(shape="RECTANGLE", aspect=0.25, edge=0.35, fade=0.25), azimuth=1.0, elevation=math.radians(70.0), size=math.radians(10.0)),)), 1.0, id="fading strip"
        ),
        pytest.param(Rig(lights=(Light(emitter=Spot(), azimuth=1.0, elevation=math.radians(50.0), size=math.radians(5.0), normalize=False),)), 1.0, id="spot"),
        pytest.param(Rig(lights=(), sky=OvercastSky(horizon=1.0), cards=(Card(elevation=math.pi / 2.0, size=math.radians(60.0)),)), 1.0 - SQUARE_ACROSS_60_DEGREES, id="sky behind a flag"),
        pytest.param(Rig(lights=(), sky=CLEAR), CLEAR.light[1] / (CLEAR.light[1] @ (0.2126, 0.7152, 0.0722)), id="clear sky"),
    ],
)
def test_a_level_gray_card_shows_the_stated_light_under_any_rig(rig: Rig, white: float | NDArray[numpy.float64], gray_card: bpy.types.Object, camera_scene: bpy.types.Scene, tmp_path: Path) -> None:
    """Put the stated lux on a card facing up from lamps at any angle, size and distance, and hide a flag between card and camera from the camera alone."""
    assert gray_card.name in camera_scene.objects
    metered = replace(rig, illuminance=2000.0, meter=Angle(elevation=math.pi / 2.0))
    use_cycles(camera_scene, samples=256, resolution=(8, 8), film_transparent=False)
    image = camera_scene.render.image_settings
    image.media_type = "IMAGE"
    image.file_format, image.color_depth = "OPEN_EXR", "32"
    path = tmp_path / "card.exr"
    camera_scene.render.filepath = str(path)

    settled(place_rig(camera_scene, metered, namespace="studio", radius=0.1))
    assert bpy.ops.render.render(write_still=True) == {"FINISHED"}

    shown = read_exr(path)[..., :3].mean((0, 1)) * 2.0**metered.exposure / GRAY
    numpy.testing.assert_allclose(shown, white, rtol=0.03)


def test_skies_of_two_rigs_lie_over_one_another_and_over_the_scene_world(scene: bpy.types.Scene) -> None:
    """Keep a rig's sky while another rig without one is placed, and show what is left whichever rig goes first."""
    home = bpy.data.worlds.new("Home")
    home.use_fake_user = True
    scene.world = home
    first, second = (bpy.data.objects.new(name, None) for name in ("First", "Second"))
    for item in (first, second):
        scene.collection.objects.link(item)
    lit, dark = Rig(sky=OvercastSky()), Rig()

    settled(place_rig(scene, lit, namespace="studio", target=first, radius=1.0))
    sky = scene.world
    assert sky is not None
    assert sky != home
    settled(place_rig(scene, dark, namespace="studio", target=second, radius=1.0))
    assert scene.world == sky

    settled(place_rig(scene, lit, namespace="studio", target=second, radius=1.0))
    over = scene.world
    assert over is not None
    assert over not in {sky, home}
    settled(remove_rig(scene, namespace="studio", target=first))
    assert scene.world == over
    settled(remove_rig(scene, namespace="studio", target=second))
    assert scene.world == home
    assert tuple(bpy.data.worlds) == (home,)
