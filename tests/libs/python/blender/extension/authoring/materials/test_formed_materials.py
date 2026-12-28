"""Materials formed from processes: compiled and lit by Cycles, edited as nodes, shared by objects that differ, and kept through an update."""

from collections.abc import Callable
from pathlib import Path
from typing import override

import bpy
from mathutils import Vector
import numpy
from numpy.typing import NDArray
import pytest

from rasm.addons.addon import Addon
from rasm.addons.layout.buttons import Button
from rasm.addons.menus import Append, Menu
from rasm.addons.operators.calls import OperatorCall
from rasm.addons.operators.operator import Operator
from rasm.blender_host.addons import Registered
from rasm.blender_host.pixels import read_exr
from rasm.blender_host.scenes import passthrough_sockets, use_cycles
from rasm.datablocks.evaluation.geometry import evaluated_mesh, member_values
from rasm.datablocks.rna.writes import write
from rasm.materials.forming.fields import Length
from rasm.materials.forming.menus import ProcessMenu
from rasm.materials.forming.placement import control_socket, displace, place_processes, rain_on, SURFACE_CHAIN, update_processes, vary_by_object
from rasm.materials.forming.processes import Coating, Layer, Process, Stock, SurfaceState
from rasm.materials.forming.recipes import RECIPES
from rasm.materials.forming.shading import surface_properties, surroundings
from rasm.materials.weathering.deposits import Leaks
from rasm.materials.weathering.storms import storm
from rasm.nodes.expressions.values import Expr
from rasm.nodes.geometry.evaluation import attach_modifier
from rasm.nodes.trees.editing import tree_of
from rasm.nodes.trees.links import socket_at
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
    background: bpy.types.Node = next(node for node in sky.node_tree.nodes if node.bl_idname == bpy.types.ShaderNodeBackground.__name__)
    settled(write(settled(socket_at(background.inputs, "Color")), {"default_value": (0.5, 0.5, 0.5, 1.0)}))
    camera_scene.world = sky
    settled(write(camera_scene, {"view_settings.view_transform": "Standard"}))
    return wall


@pytest.fixture
def neighbors(lit_wall: bpy.types.Object, camera_scene: bpy.types.Scene) -> Callable[[tuple[Process, ...]], tuple[bpy.types.Material, bpy.types.Object, bpy.types.Object]]:
    """Form one material and give each half of the picture an object that wears it."""

    def formed(processes: tuple[Process, ...], /) -> tuple[bpy.types.Material, bpy.types.Object, bpy.types.Object]:
        settled(place_processes(lit_wall, processes, name="Shared"))
        other = lit_wall.copy()
        assert other is not None
        camera_scene.collection.objects.link(other)
        lit_wall.scale.x = other.scale.x = 0.5
        other.location.x = 0.6
        material = lit_wall.active_material
        assert material is not None
        assert other.active_material == material
        return material, lit_wall, other

    return formed


# --- [OPERATIONS] -----------------------------------------------------------------------


def chain(material: bpy.types.Material) -> tuple[bpy.types.Node, ...]:
    """Read the nodes the surface of a material passes through, first to last."""
    return SURFACE_CHAIN.nodes(settled(tree_of(material)))


def titles(material: bpy.types.Material) -> list[str]:
    """Read what the nodes of a chain are called, first to last."""
    return [node.label or getattr(node, "node_tree", node).name for node in chain(material)]


def panel(origin: Vector, along: Vector, away: Vector, across: int = 1, up: int = 1) -> bpy.types.Mesh:
    """Divide a flat piece evenly along both of its sides."""
    mesh = bpy.data.meshes.new("Panel")
    rows = [origin + along * (column / across) + away * (row / up) for row in range(up + 1) for column in range(across + 1)]
    faces = [(first, first + 1, first + across + 2, first + across + 1) for row in range(up) for first in range(row * (across + 1), row * (across + 1) + across)]
    mesh.from_pydata(rows, [], faces)
    return mesh


def render(tone: float, depth: float = 0.003) -> Process:
    """Declare a process as two releases of one add-on would, alike but for the tone it leaves, and state its depth."""

    class Render(Process, frozen=True, kw_only=True):
        """Throws a render over whatever stands there."""

        thickness: Length = 0.003

        @override
        def formed(self, held: SurfaceState, seed: Expr, /) -> SurfaceState:
            """Lays it even."""
            return held.laid(Layer.of((tone, tone, tone, 1.0), 0.9, self.thickness, 0.0001), 0.01)

    return Render(thickness=depth)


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
    assert numpy.median(read_exr(picture)[..., :3]) > 0.0


def test_a_chain_stays_whole_as_nodes_move_leave_and_come_in(lit_wall: bpy.types.Object) -> None:
    """Move the pointing before the firing, take the spots out and put an artist's own group between two processes, and refuse a move that closes a circle."""
    nodes = settled(place_processes(lit_wall, RECIPES["handmade_brick"], name="Brick"))
    material = lit_wall.active_material
    assert material is not None
    tree = material.node_tree
    assert tree is not None
    assert titles(material) == ["Stock", "Units", "Matrix", "Spots", "Forming", "Firing", "Breaks", "Pointing"]
    _, _, _, spots, forming, firing, breaks, pointing = nodes

    own = bpy.data.node_groups.new("Own", "ShaderNodeTree")
    assert isinstance(own, bpy.types.ShaderNodeTree)
    passthrough_sockets(own, "Surface", bpy.types.NodeSocketBundle)
    own.links.new(own.nodes.new("NodeGroupInput").outputs[0], own.nodes.new("NodeGroupOutput").inputs[0])
    group = tree.nodes.new("ShaderNodeGroup")
    assert isinstance(group, bpy.types.ShaderNodeGroup)
    group.node_tree = own

    settled(SURFACE_CHAIN.insert(pointing, before=firing))
    settled(SURFACE_CHAIN.insert(group, after=forming, before=pointing))
    settled(SURFACE_CHAIN.remove(spots))
    assert titles(material) == ["Stock", "Units", "Matrix", "Forming", "Own", "Pointing", "Firing", "Breaks"]

    (reading,) = settled(place_processes(material, (surface_properties,), after=firing))
    tree.links.new(settled(socket_at(reading.outputs, "Hardness")), settled(control_socket(breaks, "share")))
    assert SURFACE_CHAIN.insert(firing, after=breaks).is_error()
    assert titles(material) == ["Stock", "Units", "Matrix", "Forming", "Own", "Pointing", "Firing", "Breaks"]


def test_a_saved_material_keeps_its_processes_until_it_is_updated(
    lit_wall: bpy.types.Object, neighbors: Callable[[tuple[Process, ...]], tuple[bpy.types.Material, bpy.types.Object, bpy.types.Object]]
) -> None:
    """Place the next release of a process on another material, and leave the first as it was until its own update, which keeps values and links."""
    after = render(0.1)
    material, _, _ = neighbors((render(0.6, 0.004),))
    _, node = chain(material)
    assert isinstance(node, bpy.types.ShaderNodeGroup)
    held, tree = node.node_tree, material.node_tree
    assert tree is not None
    tree.links.new(tree.nodes.new("ShaderNodeValue").outputs[0], settled(control_socket(node, "seed")))

    _, newer = settled(place_processes(lit_wall, (after,), name="Other"))
    assert isinstance(newer, bpy.types.ShaderNodeGroup)
    assert newer.node_tree != held
    assert node.node_tree == held

    assert settled(update_processes(material, {"studio": {"render": (after,)}})) == (node,)
    assert node.node_tree == newer.node_tree
    assert settled(control_socket(node, "thickness")).path_resolve("default_value") == pytest.approx(0.004)
    assert settled(control_socket(node, "seed")).is_linked
    assert titles(material) == ["Stock", "Render"]


def test_objects_that_share_a_material_differ_by_values_of_their_own(
    neighbors: Callable[[tuple[Process, ...]], tuple[bpy.types.Material, bpy.types.Object, bpy.types.Object]], scene: bpy.types.Scene, tmp_path: Path
) -> None:
    """Darken one of two walls through a custom property, the other keeping what the material states for both."""
    material, _, dark = neighbors((Stock(color=(0.8, 0.8, 0.8, 1.0)),))
    (stock,) = chain(material)
    settled(vary_by_object(settled(control_socket(stock, "color")), {dark: (0.02, 0.02, 0.02, 1.0)}))
    use_cycles(scene, resolution=(64, 40), film_transparent=False)
    picture = tmp_path / "walls.png"
    scene.render.filepath = str(picture)
    assert bpy.ops.render.render(write_still=True) == {"FINISHED"}
    left, right = numpy.split(read_exr(picture)[..., :3], 2, axis=1)
    assert numpy.median(left) > 4.0 * numpy.median(right) > 0.0


def test_a_mesh_and_a_storm_belong_to_the_object_that_asked(neighbors: Callable[[tuple[Process, ...]], tuple[bpy.types.Material, bpy.types.Object, bpy.types.Object]]) -> None:
    """Divide and rain on objects of one material each on its own, one Water process serving every storm of a name."""
    material, first, second = neighbors(RECIPES["handmade_brick"])
    settled(displace(first, material, 0.01))
    assert [item.type for item in first.modifiers] == ["SUBSURF"]
    assert not second.modifiers
    assert "relief_spacing" not in second

    for wall in (first, second):
        settled(rain_on(wall))
    assert titles(material).count("Water") == 1
    assert [item.type for item in second.modifiers] == ["NODES"]


def test_runs_start_at_the_gutter_above_a_wall(lit_wall: bpy.types.Object, linked: Callable[[bpy.types.Mesh], bpy.types.Object], scene: bpy.types.Scene, tmp_path: Path) -> None:
    """Hang a gutter over the left half of a wall, link what stands above to the runs, and find them there alone."""
    linked(panel(Vector((0.0, -0.05, 0.76)), Vector((0.6, 0.0, 0.0)), Vector((0.0, 0.05, 0.0))))
    runs = Leaks(film=Coating(color=(0.01, 0.01, 0.01, 1.0), hiding=0.000001), width=0.04, length=3.0)
    _, above, stain = settled(place_processes(lit_wall, (Stock(color=(0.8, 0.8, 0.8, 1.0)), surroundings, runs), name="Stained"))
    tree = above.id_data
    assert isinstance(tree, bpy.types.ShaderNodeTree)
    for source, control in (("sheltered", "share"), ("eave_height", "drop")):
        tree.links.new(settled(control_socket(above, source, output=True)), settled(control_socket(stain, control)))
    use_cycles(scene, resolution=(64, 40), film_transparent=False)
    picture = tmp_path / "stained.png"
    scene.render.filepath = str(picture)
    assert bpy.ops.render.render(write_still=True) == {"FINISHED"}
    left, right = numpy.split(read_exr(picture)[4:, :, :3], 2, axis=1)
    assert numpy.mean(right) > 1.5 * numpy.mean(left)


def test_a_gutter_wets_the_wall_below_it_with_all_it_lets_go(addon: Addon, linked: Callable[[bpy.types.Mesh], bpy.types.Object]) -> None:
    """Show ten minutes of a leak at once, move a board under half of the gutter, and find every liter on the faces still open to it."""
    wall = linked(panel(Vector(), Vector((1.2, 0.0, 0.0)), Vector((0.0, 0.0, 0.6)), 12, 6))
    gutter = linked(panel(Vector((0.0, -0.1, 0.7)), Vector((0.6, 0.0, 0.0)), Vector((0.0, 0.1, 0.0))))
    board = linked(panel(Vector((0.0, -0.1, 0.65)), Vector((0.3, 0.0, 0.0)), Vector((0.0, 0.1, 0.0))))
    board.location.x = -2.0
    leak: dict[str, bpy.types.Object | float] = {"source_origin": gutter, "shelter": board, "rain": 0.0, "source_rate": 1.0e-6, "source_concentration": 2.0, "moment": 600.0}
    settled(attach_modifier(storm.group, wall, addon.manifest.id, leak))

    def received() -> tuple[NDArray[numpy.generic], float]:
        with evaluated_mesh(wall, bpy.context.evaluated_depsgraph_get(), preserve_all_data_layers=True) as held:
            attributes = settled(held).attributes
            water, salt = (member_values(attributes[f"water_received_{name}"], "data").reshape(6, 12) for name in ("water", "salt"))
            numpy.testing.assert_allclose(salt, water * 2.0, rtol=1e-4)
            return water, float(water.sum() * 0.01)

    water, liters = received()
    assert liters == pytest.approx(6.0e-4, rel=1e-3)
    assert (water[:, :6] > 0.0).all()
    assert not water[:, 6:].any()
    assert (water[-1, :6] > water[0, :6]).all()

    board.location.x = 0.0
    water, liters = received()
    assert liters == pytest.approx(6.0e-4, rel=1e-3)
    assert not water[:, :3].any()


def test_a_studio_places_its_own_process_from_the_menu(addon: Addon, registered: Registered, lit_wall: bpy.types.Object) -> None:
    """Offer a process this package has never seen, and place it by the command its row runs."""
    offered, *_ = ProcessMenu(key="studio_processes", processes={"studio": {"render": (render(0.5),)}}, recipes={}).declarations(addon)
    assert isinstance(offered, Append)
    menus = [item.target for item in offered.items if isinstance(item, Button) and isinstance(item.target, Menu)]
    groups = [item.target for menu in menus if isinstance(menu.items, tuple) for item in menu.items if isinstance(item, Button) and isinstance(item.target, Menu)]
    rows = [item.target for group in groups if isinstance(group.items, tuple) for item in group.items if isinstance(item, Button)]
    (command,) = (row for row in rows if isinstance(row, OperatorCall) and "studio_render" in row.values.values())
    assert isinstance(command.operator, Operator)
    category, name = registered((command.operator,)).name(bpy.types.Operator, command.operator.key).split(".")
    layer = bpy.context.view_layer
    assert layer is not None
    layer.objects.active = lit_wall
    assert getattr(getattr(bpy.ops, category), name)("EXEC_DEFAULT", **command.values) == {"FINISHED"}
    material = lit_wall.active_material
    assert material is not None
    assert titles(material) == ["Stock", "Render"]
