"""Materials formed from processes, compiled and lit by Cycles on the processor."""

import bpy
from mathutils import Vector
import numpy
import pytest

from rasm.addons.lifecycle.identity import Identity
from rasm.blender_host.pixels import read_exr
from rasm.blender_host.scenes import use_cycles
from rasm.materials.patterns.placement import form_material
from rasm.materials.patterns.recipes import RECIPES
from rasm.testing.outcomes import settled

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def lit_wall(camera_scene: bpy.types.Scene) -> bpy.types.Object:
    """Fill the picture with an upright wall 1.2 m wide, under an even sky and a sun that rakes it from the upper left."""
    width, height = 1.2, 0.75
    mesh = bpy.data.meshes.new("Wall")
    mesh.from_pydata(((0.0, 0.0, 0.0), (width, 0.0, 0.0), (width, 0.0, height), (0.0, 0.0, height)), (), ((0, 1, 2, 3),))
    wall = bpy.data.objects.new("Wall", mesh)

    camera = camera_scene.camera
    assert camera is not None
    lens = camera.data
    assert isinstance(lens, bpy.types.Camera)
    lens.type, lens.ortho_scale = "ORTHO", width
    camera.location = (width / 2.0, -2.0, height / 2.0)
    camera.rotation_euler = Vector((0.0, -1.0, 0.0)).to_track_quat("Z", "Y").to_euler()

    light = bpy.data.lights.new("Sun", "SUN")
    assert isinstance(light, bpy.types.SunLight)
    light.energy, light.angle = 3.0, 0.0
    sun = bpy.data.objects.new("Sun", light)
    sun.rotation_euler = Vector((-0.7, -0.5, 0.6)).to_track_quat("Z", "Y").to_euler()
    for item in (wall, sun):
        camera_scene.collection.objects.link(item)

    sky = bpy.data.worlds.new("Sky")
    assert sky.node_tree is not None
    background = next(node for node in sky.node_tree.nodes if isinstance(node, bpy.types.ShaderNodeBackground))
    color = background.inputs["Color"]
    assert isinstance(color, bpy.types.NodeSocketColor)
    color.default_value = (0.5, 0.5, 0.5, 1.0)
    camera_scene.world = sky
    return wall


# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.timeout(300)
@pytest.mark.parametrize("recipe", RECIPES)
def test_cycles_compiles_each_recipe_and_its_wall_returns_light(
    recipe: str, identity: Identity, lit_wall: bpy.types.Object, scene: bpy.types.Scene, pytestconfig: pytest.Config, capfd: pytest.CaptureFixture[str]
) -> None:
    """Fit the shader of a whole chain of processes in the 255 stack slots Cycles has, and keep its picture as `recipes/<recipe>.png` with the session's evidence.

    Cycles prints an error for a shader that needs more slots and renders it black.
    """
    settled(form_material(lit_wall, RECIPES[recipe], identity.manifest.id, name=recipe))
    picture = pytestconfig.getoption("--blender-artifacts") / "recipes" / f"{recipe}.png"
    picture.parent.mkdir(exist_ok=True)
    use_cycles(scene, resolution=(480, 300), film_transparent=False)
    scene.view_settings.view_transform = "Standard"
    scene.render.filepath = str(picture)

    capfd.readouterr()
    assert bpy.ops.render.render(write_still=True) == {"FINISHED"}
    printed = "".join(capfd.readouterr())

    assert "out of SVM stack space" not in printed, printed
    assert numpy.median(read_exr(picture)[..., :3]) > 0.0
