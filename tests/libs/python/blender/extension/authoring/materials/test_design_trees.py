"""Material designs as node trees: what an artist changes stays through links, names, units, shared designs, files and other extensions."""

from collections.abc import Callable

import bpy
from expression import Ok
import numpy
import pytest

from rasm.addons.addon import Addon
from rasm.addons.registration.declarations import Declarations
from rasm.blender_host.plugin import BlendFile
from rasm.materials.designs.definitions import shared_definitions
from rasm.materials.designs.materials import MaterialDesign
from rasm.materials.designs.nodes import ControlSocket, GroupNode, StageNode
from rasm.materials.designs.trees import DesignTree
from rasm.testing.listings import material_library, material_listing
from rasm.testing.outcomes import settled
from rasm.textures.materials.designs import Design
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.listing import Listing, Role, Stage

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture(scope="module")
def listing(tmp_path_factory: pytest.TempPathFactory) -> Listing:
    """Read the stages the shader library declares."""
    return settled(Listing.read([material_listing(tmp_path_factory.mktemp("listing") / "materials.json")]))


@pytest.fixture
def tree(scene: bpy.types.Scene, registered: Callable[[Declarations], Addon], listing: Listing) -> DesignTree:  # ruff: ignore[unused-function-parameter]
    """Offer the stages of the listing, and make an empty design in meters."""
    registered((shared_definitions(lambda: Ok(listing)),))
    return settled(DesignTree.new("Wall", 1.0))


@pytest.fixture(scope="module")
def library(tmp_path_factory: pytest.TempPathFactory) -> MaterialLibrary:
    """Open the native library built last, skipping where none is built."""
    built = material_library()
    if built is None:
        pytest.skip("No native material library is built here")
    return settled(MaterialLibrary.open(path=built, archives=tmp_path_factory.mktemp("archives")))


# --- [OPERATIONS] -----------------------------------------------------------------------


def measured(listing: Listing) -> tuple[Stage, str]:
    """Find a stage that forms a substance, and a length of it that can follow a field."""
    return next(
        (stage, control.path) for stage in listing.stages.values() if stage.role is Role.SUBSTANCE for control in stage.controls if control.code == "m" and control.varies and control.lanes == 1
    )


def shared_field(tree: DesignTree, name: str, value: float) -> StageNode:
    """Add a constant field that every design laying this one can set."""
    field = tree.add("field_value")
    field.controls["value"], field.title = value, name
    return field


def sources(tree: DesignTree, node: bpy.types.Node) -> dict[str, str]:
    """Name what feeds each input of a node."""
    return {link.to_socket.name: link.from_node.name for link in tree.links if link.to_node == node}


# --- [TESTS] ----------------------------------------------------------------------------


def test_a_control_returns_to_its_own_value_after_following_a_field(tree: DesignTree, listing: Listing) -> None:
    """Answer a field across the usual range of the control, and leave the value beneath alone."""
    stage, path = measured(listing)
    node, field = tree.add(stage.name), tree.add("field_value")
    before = node.controls[path]
    settled(tree.follow(node, path, field))
    socket = next(socket for socket in node.inputs if socket.identifier == path)
    assert isinstance(socket, ControlSocket)
    control = next(control for control in stage.controls if control.path == path)
    assert (socket.is_linked, [knot["at"] for knot in socket.knots]) == (True, [0.0, 1.0])
    numpy.testing.assert_allclose([knot["value"] for knot in socket.knots], (control.usual_least or 0.0, 1.0 if control.usual_most is None else control.usual_most), rtol=1e-6)
    settled(tree.release(node, path))
    assert path not in {held.identifier for held in node.inputs}
    assert node.controls[path] == before


def test_a_field_refuses_to_follow_a_stage(tree: DesignTree, listing: Listing) -> None:
    """Fault a stage handed in as a field, with no link made."""
    stage, path = measured(listing)
    node, other = tree.add(stage.name), tree.add(stage.name)
    links = len(tree.links)
    assert tree.follow(node, path, other).is_error()
    assert len(tree.links) == links


def test_steps_stay_joined_when_one_is_moved_or_removed(tree: DesignTree, listing: Listing) -> None:
    """Feed what stood before a step into what came after it."""
    stage, _ = measured(listing)
    first, second, third = (tree.add(stage.name) for _ in range(3))
    assert tree.runs == ((first, second, third),)
    tree.move(third, -2)
    assert tree.runs == ((third, first, second),)
    tree.remove(first)
    assert tree.runs == ((third, second),)


def test_inputs_of_a_shared_design_outlive_other_fields(tree: DesignTree, scene: bpy.types.Scene) -> None:  # ruff: ignore[unused-function-parameter]
    """Keep a value and a link through a rename and a removal, and give a later field an input of its own."""
    wall = settled(DesignTree.new("North Wall", 1.0))
    heat, soot = shared_field(tree, "Heat", 900.0), shared_field(tree, "Soot", 0.2)
    laid, mask = wall.lay(tree), wall.add("field_value")
    settled(laid.vary({"Heat": 1310.0}))
    settled(wall.follow(laid, "Soot", mask))
    assert (dict(laid.varied), sources(wall, laid)) == ({"Heat": 1310.0}, {"Soot": mask.name})
    soot.title = "Smoke"
    assert (dict(laid.varied), sources(wall, laid)) == ({"Heat": 1310.0}, {"Smoke": mask.name})
    gone = next(socket.identifier for socket in laid.inputs if socket.name == "Heat")
    tree.remove(heat)
    shared_field(tree, "Salt", 0.5)
    assert {socket.name for socket in laid.inputs} == {"Surface", "Smoke", "Salt"}
    assert gone not in {socket.identifier for socket in laid.inputs}
    assert (dict(laid.varied), sources(wall, laid)) == ({}, {"Smoke": mask.name})


def test_a_shared_design_takes_back_what_a_wall_held(tree: DesignTree) -> None:
    """Follow the design again once a wall gives its value up, and name the inputs there are for a wrong one."""
    wall = settled(DesignTree.new("North Wall", 1.0))
    shared_field(tree, "Heat", 900.0)
    laid = wall.lay(tree)
    settled(laid.vary({"Heat": 1310.0}))
    assert laid.vary({"Heet": 1000.0}).is_error()
    assert dict(laid.varied) == {"Heat": 1310.0}
    settled(laid.vary({"Heat": None}))
    assert dict(laid.varied) == {}


def test_blender_reports_what_a_worn_design_reads(tree: DesignTree, linked: Callable[[bpy.types.Mesh | bpy.types.Curve], bpy.types.Object], listing: Listing) -> None:
    """Hear a stroke on an image inside a shared design, and an edit of that design, on the object whose wall lays it."""
    wall, image = settled(DesignTree.new("North Wall", 1.0)), bpy.data.images.new("Damage", 8, 8)
    mask = tree.add("field_picture")
    next(iter(mask.pictures)).image = image
    stage, path = measured(listing)
    settled(tree.follow(tree.add(stage.name), path, mask))
    wall.lay(tree)
    mesh = bpy.data.meshes.new("Wall")
    mesh.from_pydata(((0, 0, 0), (1, 0, 0), (1, 1, 0)), (), ((0, 1, 2),))
    settled(MaterialDesign.place(bpy.context, linked(mesh), wall))
    assert wall.sources == {wall, tree, image}
    heard = set[str]()

    def listen(_scene: bpy.types.Scene, graph: bpy.types.Depsgraph) -> None:
        heard.update(update.id.original.name for update in graph.updates if update.id is not None)

    bpy.context.view_layer.update()
    bpy.app.handlers.depsgraph_update_post.append(listen)
    try:
        image.update_tag()
        tree.update_tag()
        bpy.context.view_layer.update()
    finally:
        bpy.app.handlers.depsgraph_update_post.remove(listen)
    assert {image.name, tree.name} <= heard


def test_no_design_lays_one_that_lays_it(tree: DesignTree) -> None:
    """See a circle through a design in between."""
    middle, outer = (settled(DesignTree.new(name, 1.0)) for name in ("Middle", "Outer"))
    middle.lay(tree)
    outer.lay(middle)
    assert (outer.lays(tree), tree.lays(outer)) == (True, False)


def test_lengths_keep_their_size_in_new_units(tree: DesignTree, listing: Listing) -> None:
    """Hold a hundred times the number once a unit is a centimeter."""
    stage, path = measured(listing)
    node = tree.add(stage.name)
    node.controls[path] = 0.02
    tree.rescale(0.01)
    assert node.controls[path] == pytest.approx(2.0, rel=1e-6)


def test_a_design_changes_hands_between_extensions(tree: DesignTree, registered: Callable[[Declarations], Addon], listing: Listing) -> None:
    """Keep nodes, values and links while a second extension offers the same designs, and hand them back after it."""
    stage, path = measured(listing)
    node = tree.add(stage.name)
    node.controls[path] = 0.02
    settled(tree.follow(node, path, tree.add("field_value")))
    before = type(tree)
    registered((shared_definitions(lambda: Ok(listing)),))
    held = bpy.data.node_groups["Wall"]
    assert isinstance(held, DesignTree)
    assert type(held) is not before
    (stood,) = (found for found in held.nodes if isinstance(found, StageNode) and found.stage == stage.name)
    assert (stood.controls[path], [link.to_socket.identifier for link in held.links if link.to_node == stood]) == (pytest.approx(0.02), [path])


def test_a_design_reopens_with_its_shared_designs(tree: DesignTree, blend_file: BlendFile) -> None:
    """Keep the inputs of a laid design, the value held there and the link behind it in the file."""
    wall = settled(DesignTree.new("North Wall", 1.0))
    shared_field(tree, "Heat", 900.0)
    shared_field(tree, "Soot", 0.2)
    laid = wall.lay(tree)
    settled(laid.vary({"Heat": 1310.0}))
    settled(wall.follow(laid, "Soot", wall.add("field_value")))
    for block in (wall, tree):
        block.use_fake_user = True
    before, name = [(socket.name, socket.identifier, socket.is_linked) for socket in laid.inputs], laid.name
    blend_file.save()
    blend_file.open()
    opened = bpy.data.node_groups["North Wall"].nodes[name]
    assert isinstance(opened, GroupNode)
    assert [(socket.name, socket.identifier, socket.is_linked) for socket in opened.inputs] == before
    assert dict(opened.varied) == {"Heat": 1310.0}


def test_nodes_give_back_the_design_they_were_placed_from(tree: DesignTree, library: MaterialLibrary, listing: Listing) -> None:
    """State the same text after a round through nodes, and change one node for one edit."""
    stage, path = measured(listing)
    text = {
        "formed": [{"stage": stage.name, "base": next(iter(stage.bases)), path: {"field": "heat", "knots": [[0.0, 0.01], [1.0, 0.02]]}}, {"stage": stage.name, "name": "top"}],
        "fields": {"heat": {"stage": "field_value", "value": 0.4}},
    }
    design = settled(Design.read(library, text))
    settled(tree.place(design))
    assert settled(tree.design(library)).text == design.text
    nodes = {node.name: node.as_pointer() for node in tree.nodes}
    assert settled(tree.edit(library, {"fields.heat.value": 0.6}))
    assert {node.name: node.as_pointer() for node in tree.nodes} == nodes
    assert settled(tree.design(library)).value("fields.heat.value") == pytest.approx(0.6)
    assert settled(tree.edit(library, {"fields.heat.value": 0.6})) is False


def test_an_edit_points_its_node_to_the_image_it_was_given(tree: DesignTree, library: MaterialLibrary, listing: Listing) -> None:
    """Show the painted image itself on the node, where a copy would miss the next stroke."""
    stage, _ = measured(listing)
    settled(tree.place(settled(Design.read(library, {"formed": [{"stage": stage.name}]}))))
    image = bpy.data.images.new("Damage", 8, 8, float_buffer=True)
    settled(tree.edit(library, {"fields.damage": {"stage": "field_picture", "picture": image}}))
    (node,) = (node for node in tree.nodes if isinstance(node, StageNode) and node.stage == "field_picture")
    assert [slot.image for slot in node.pictures if slot.image] == [image]
