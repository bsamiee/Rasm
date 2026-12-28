"""Materials formed from processes: compiled and lit by Cycles, shared by objects that differ, and wetted by what a source lets go."""

from collections.abc import Callable, Mapping
from pathlib import Path
from typing import Final

import bpy
from mathutils import Vector
import numpy
from numpy.typing import NDArray
import OpenImageIO
import pytest

from rasm.addons.addon import Addon
from rasm.blender_host.pixels import read_exr
from rasm.blender_host.scenes import use_cycles
from rasm.datablocks.evaluation.geometry import evaluated_mesh
from rasm.datablocks.rna.descriptors import member_values
from rasm.datablocks.rna.writes import write
from rasm.materials.forming.aggregates import Patches
from rasm.materials.forming.fields import Coverage
from rasm.materials.forming.placement import control_socket, place_processes, vary_by_object
from rasm.materials.forming.processes import Coating, Stock
from rasm.materials.forming.recipes import RECIPES
from rasm.materials.weathering.storms import storm
from rasm.nodes.geometry.evaluation import attach_modifier
from rasm.nodes.trees.keys import KeyedTree
from rasm.nodes.trees.links import socket_at
from rasm.testing.outcomes import settled

# --- [VALUES] ---------------------------------------------------------------------------

LEAK: Final[Mapping[str, float]] = {"rain": 0.0, "source_rate": 1.0e-6, "moment": 600.0}

# --- [OPERATIONS] -----------------------------------------------------------------------


def received(wall: bpy.types.Object, name: str) -> NDArray[numpy.float32]:
    """Read what each face of a wall took in, for each square meter of it."""
    with evaluated_mesh(wall, bpy.context.evaluated_depsgraph_get(), preserve_all_data_layers=True) as held:
        return member_values(settled(held).attributes[f"water_received_{name}"], "data").astype(numpy.float32)


def panel(origin: Vector, along: Vector, away: Vector, across: int = 1, up: int = 1) -> bpy.types.Mesh:
    """Divide a flat piece evenly along both of its sides."""
    mesh = bpy.data.meshes.new("Panel")
    rows = [origin + along * (column / across) + away * (row / up) for row in range(up + 1) for column in range(across + 1)]
    faces = [(first, first + 1, first + across + 2, first + across + 1) for row in range(up) for first in range(row * (across + 1), row * (across + 1) + across)]
    mesh.from_pydata(rows, [], faces)
    return mesh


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
    background: bpy.types.Node = next(node for node in sky.node_tree.nodes if node.bl_idname == bpy.types.ShaderNodeBackground.__name__)
    settled(write(settled(socket_at(background.inputs, "Color")), {"default_value": (0.5, 0.5, 0.5, 1.0)}))
    camera_scene.world = sky
    settled(write(camera_scene, {"view_settings.view_transform": "Standard"}))
    return wall


# --- [TESTS] ----------------------------------------------------------------------------


@pytest.mark.timeout(300)
@pytest.mark.parametrize("recipe", RECIPES)
def test_cycles_compiles_each_recipe_and_its_wall_returns_light(
    recipe: str, lit_wall: bpy.types.Object, scene: bpy.types.Scene, pytestconfig: pytest.Config, capfd: pytest.CaptureFixture[str]
) -> None:
    """Fit the shader of a whole chain of processes in the 255 stack slots Cycles has, and keep its picture as `recipes/<recipe>.png` with the session's evidence.

    Cycles prints an error for a shader that needs more slots and renders it black.
    """
    settled(place_processes(lit_wall, RECIPES[recipe], name=recipe))
    picture = pytestconfig.getoption("--blender-artifacts") / "recipes" / f"{recipe}.png"
    picture.parent.mkdir(exist_ok=True)
    use_cycles(scene, resolution=(480, 300), film_transparent=False)
    scene.render.filepath = str(picture)

    capfd.readouterr()
    assert bpy.ops.render.render(write_still=True) == {"FINISHED"}
    printed = "".join(capfd.readouterr())

    assert "out of SVM stack space" not in printed, printed
    assert numpy.median(numpy.asarray(OpenImageIO.ImageBuf(str(picture)).get_pixels())[..., :3]) > 0.0


def test_objects_that_share_a_material_differ_by_a_factor_of_their_own(lit_wall: bpy.types.Object, camera_scene: bpy.types.Scene, tmp_path: Path) -> None:
    """Paint one of two walls through a custom property, the other keeping the share the material states for both."""
    paint = Patches(film=Coating(color=(0.02, 0.02, 0.02, 1.0)), place=Coverage(share=0.0))
    _, painted = settled(place_processes(lit_wall, (Stock(color=(0.8, 0.8, 0.8, 1.0)), paint), name="Shared"))
    other = lit_wall.copy()
    assert other is not None
    camera_scene.collection.objects.link(other)
    lit_wall.scale.x = other.scale.x = 0.5
    other.location.x = 0.6
    settled(vary_by_object(settled(control_socket(painted, "place_share")), {other: 1.0}))
    use_cycles(camera_scene, resolution=(64, 40), film_transparent=False)
    picture = tmp_path / "walls.exr"
    camera_scene.render.filepath, camera_scene.render.image_settings.file_format = str(picture), "OPEN_EXR"
    assert bpy.ops.render.render(write_still=True) == {"FINISHED"}
    left, right = numpy.split(read_exr(picture)[..., :3], 2, axis=1)
    assert numpy.median(left) > 4.0 * numpy.median(right) > 0.0


def test_a_gutter_wets_the_wall_below_it_with_all_it_lets_go(addon: Addon, linked: Callable[[bpy.types.Mesh], bpy.types.Object]) -> None:
    """Show ten minutes of a leak at once, then move a board under half of the gutter, which keeps what falls on it from the wall."""
    wall = linked(panel(Vector(), Vector((1.2, 0.0, 0.0)), Vector((0.0, 0.0, 0.6)), 12, 6))
    gutter = linked(panel(Vector((0.0, -0.1, 0.7)), Vector((0.6, 0.0, 0.0)), Vector((0.0, 0.1, 0.0))))
    board = linked(panel(Vector((0.0, -0.1, 0.65)), Vector((0.3, 0.0, 0.0)), Vector((0.0, 0.1, 0.0))))
    board.location.x = -2.0
    settled(attach_modifier(storm.group, wall, addon.manifest.id, {**LEAK, "source_origin": gutter, "shelter": board, "source_concentration": 2.0}))
    water = received(wall, "water").reshape(6, 12)
    assert water.sum() * 0.01 == pytest.approx(6.0e-4, rel=1e-3)
    assert not water[:, 6:].any()
    numpy.testing.assert_allclose(received(wall, "salt").reshape(6, 12), water * 2.0, rtol=1e-4)

    board.location.x = 0.0
    water[:, :3] = 0.0
    numpy.testing.assert_allclose(received(wall, "water").reshape(6, 12), water, rtol=1e-4)


def test_an_outlet_divides_its_water_between_the_curves_in_reach(addon: Addon, linked: Callable[[bpy.types.Mesh | bpy.types.Curve], bpy.types.Object]) -> None:
    """Move an outlet of one point from the head of one curve to that of another. Between them it feeds both alike."""
    wall = linked(panel(Vector((-0.4, 0.0, 0.0)), Vector((0.8, 0.0, 0.0)), Vector((0.0, 0.0, 0.5)), 10, 2))
    point = bpy.data.meshes.new("Outlet")
    point.from_pydata([(0.0, -0.1, 0.45)], [], [])
    outlet = linked(point)
    tracks = bpy.data.curves.new("Guides", "CURVE")
    assert isinstance(tracks, bpy.types.Curve)
    tracks.dimensions = "3D"
    for x in (-0.2, 0.2):
        track = tracks.splines.new("POLY")
        track.points.add(1)
        track.points.foreach_set("co", (x, 0.0, 0.45, 1.0, x, 0.0, 0.0, 1.0))
    settled(attach_modifier(storm.group, wall, addon.manifest.id, {**LEAK, "source_origin": outlet, "guides": linked(tracks), "hold": 0.25}))

    def halves(x: float) -> tuple[float, float]:
        outlet.location.x = x
        left, right = numpy.split(received(wall, "water").reshape(2, 10), 2, axis=1)
        return float(left.sum()), float(right.sum())

    fed, dry = halves(-0.2)
    assert fed > 0.0
    assert dry == 0.0
    assert halves(0.0) == pytest.approx((fed / 2.0, fed / 2.0))
    assert halves(0.2) == pytest.approx((0.0, fed))


def test_water_shoots_clear_of_a_full_edge_and_drips_below_a_wet_one(addon: Addon, linked: Callable[[bpy.types.Mesh], bpy.types.Object]) -> None:
    """Pour a stream and then a trickle on a tray that leans down along X, whose storm hands its water to the ground 0.7 m below."""
    ground = linked(panel(Vector((-1.0, -1.0, 0.0)), Vector((2.0, 0.0, 0.0)), Vector((0.0, 2.0, 0.0)), 40, 40))
    tray = linked(panel(Vector((-0.1, 0.0, 0.8)), Vector((0.1, 0.0, -0.1)), Vector((0.0, 0.1, 0.0))))
    point = bpy.data.meshes.new("Spout")
    point.from_pydata([(-0.05, 0.05, 0.85)], [], [])
    timing = {**LEAK, "moment": 60.0, "step": 0.1}
    modifier = settled(attach_modifier(storm.group, tray, addon.manifest.id, {**timing, "source_origin": linked(point), "source_rate": 1.0e-3}))
    settled(attach_modifier(storm.group, ground, addon.manifest.id, {**timing, "source_origin": tray, "source_storm": "water", "source_spread": 0.0}))

    stream = received(ground, "water").reshape(40, 40)
    assert stream[:, 24:].sum() > 0.5 * stream.sum() > 0.0
    settled(settled(KeyedTree.used_by(modifier, addon.manifest.id)).write(modifier, {"source_rate": 1.0e-6}))
    trickle = received(ground, "water").reshape(40, 40)
    assert trickle.sum() > 0.0
    assert not trickle[:, 22:].any()


def test_a_storm_first_seen_at_a_later_frame_holds_the_water_until_then(addon: Addon, linked: Callable[[bpy.types.Mesh], bpy.types.Object], scene: bpy.types.Scene) -> None:
    """Open a playing storm a second after its first drop, as a machine of a farm does, where a minute of weather passes in each."""
    scene.frame_set(1 + scene.render.fps)
    wall = linked(panel(Vector(), Vector((1.2, 0.0, 0.0)), Vector((0.0, 0.0, 0.6)), 12, 6))
    gutter = linked(panel(Vector((0.0, -0.1, 0.7)), Vector((0.6, 0.0, 0.0)), Vector((0.0, 0.1, 0.0))))
    settled(attach_modifier(storm.group, wall, addon.manifest.id, {**LEAK, "pace": 60.0, "source_origin": gutter}))
    assert received(wall, "water").sum() * 0.01 == pytest.approx(6.0e-5, rel=1e-3)
