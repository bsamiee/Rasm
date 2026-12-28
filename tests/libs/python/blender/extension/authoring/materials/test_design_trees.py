"""Material designs as node trees: what an artist changes stays through links, names, units, shared designs, files and other extensions."""

from collections.abc import Callable

import bpy
import pytest

from rasm.addons.addon import Addon
from rasm.addons.registration.declarations import Declarations
from rasm.blender_host.plugin import BlendFile
from rasm.materials.designs.definitions import shared_definitions
from rasm.materials.designs.materials import MaterialDesign
from rasm.materials.designs.nodes import GroupNode, StageNode
from rasm.materials.designs.trees import DesignTree
from rasm.nodes.trees.links import links_of
from rasm.testing.listings import material_library
from rasm.testing.outcomes import settled
from rasm.textures.materials.designs import Design
from rasm.textures.materials.library import MaterialLibrary
from rasm.textures.materials.listing import packaged_listing, Role, Stage

# --- [FIXTURES] -------------------------------------------------------------------------


@pytest.fixture
def tree(scene: bpy.types.Scene, registered: Callable[[Declarations], Addon]) -> DesignTree:  # ruff: ignore[unused-function-parameter]
    """Offer the stages of the listing, and make an empty design in meters."""
    registered((shared_definitions(packaged_listing),))
    return settled(DesignTree.new("Wall", 1.0))


@pytest.fixture
def library() -> MaterialLibrary:
    """Open the native library built last, skipping where none is built."""
    path = material_library()
    if path is None:
        pytest.skip("No native material library is built here")
    return settled(MaterialLibrary.open(path=path))


# --- [OPERATIONS] -----------------------------------------------------------------------


def measured() -> tuple[Stage, str]:
    """Find a stage that forms a substance, and a length of it that can follow a field."""
    stages = (stage for stage in settled(packaged_listing()).stages.values() if stage.role is Role.SUBSTANCE)
    return next((stage, control.path) for stage in stages for control in stage.controls if control.code == "m" and control.varies and control.lanes == 1)


def shared_field(tree: DesignTree, name: str, value: float) -> StageNode:
    """Add a constant field that every design laying this one can set."""
    field = tree.add("field_value")
    field.controls["value"], field.title = value, name
    return field


def sources(node: bpy.types.Node) -> dict[str, str]:
    """Name what feeds each input of a node."""
    return {socket.name: link.from_node.name for socket in node.inputs for link in links_of(socket) if link.from_node is not None}


# --- [TESTS] ----------------------------------------------------------------------------


def test_a_length_beneath_a_field_keeps_its_size_in_new_units(tree: DesignTree) -> None:
    """Return a control to a hundred times the number once it followed a field and a unit became a centimeter."""
    stage, path = measured()
    node = tree.add(stage.name)
    node.controls[path] = 0.02
    settled(tree.follow(node, path, tree.add("field_value")))
    tree.rescale(0.01)
    settled(tree.release(node, path))
    assert path not in {socket.identifier for socket in node.inputs}
    assert node.controls[path] == pytest.approx(2.0, rel=1e-6)


def test_steps_stay_joined_when_one_is_moved_or_removed(tree: DesignTree) -> None:
    """Feed what stood before a step into what came after it."""
    stage, _ = measured()
    first, second, third = (tree.add(stage.name) for _ in range(3))
    tree.move(third, -2)
    assert tree.runs == ((third, first, second),)
    tree.remove(first)
    assert tree.runs == ((third, second),)


def test_inputs_of_a_shared_design_outlive_other_fields(tree: DesignTree) -> None:
    """Keep a value and a link through a rename and a removal, and give a later field an input of its own."""
    wall = settled(DesignTree.new("North Wall", 1.0))
    heat, soot = shared_field(tree, "Heat", 900.0), shared_field(tree, "Soot", 0.2)
    laid, mask = wall.lay(tree), wall.add("field_value")
    settled(laid.vary({"Heat": 1310.0}))
    settled(wall.follow(laid, "Soot", mask))
    soot.title = "Smoke"
    assert (dict(laid.varied), sources(laid)) == ({"Heat": 1310.0}, {"Smoke": mask.name})
    gone = next(socket.identifier for socket in laid.inputs if socket.name == "Heat")
    tree.remove(heat)
    shared_field(tree, "Salt", 0.5)
    assert {socket.name for socket in laid.inputs} == {"Surface", "Smoke", "Salt"}
    assert gone not in {socket.identifier for socket in laid.inputs}
    assert (dict(laid.varied), sources(laid)) == ({}, {"Smoke": mask.name})


def test_blender_reports_what_a_worn_design_reads(tree: DesignTree, linked: Callable[[bpy.types.Mesh | bpy.types.Curve], bpy.types.Object]) -> None:
    """Hear a stroke on an image inside a shared design, and an edit of that design, on the object whose wall lays it."""
    wall, image = settled(DesignTree.new("North Wall", 1.0)), bpy.data.images.new("Damage", 8, 8)
    mask = tree.add("field_picture")
    next(iter(mask.pictures)).image = image
    stage, path = measured()
    settled(tree.follow(tree.add(stage.name), path, mask))
    wall.lay(tree)
    settled(MaterialDesign.place(bpy.context, linked(bpy.data.meshes.new("Wall")), wall))
    heard, layer = set[bpy.types.ID | None](), bpy.context.view_layer
    assert layer is not None

    def listen(_scene: bpy.types.Scene, graph: bpy.types.Depsgraph) -> None:
        heard.update(update.id.original for update in graph.updates if update.id is not None)

    layer.update()
    bpy.app.handlers.depsgraph_update_post.append(listen)
    try:
        image.update_tag()
        tree.update_tag()
        layer.update()
    finally:
        bpy.app.handlers.depsgraph_update_post.remove(listen)
    assert {image, tree} <= heard


def test_no_design_lays_one_that_lays_it(tree: DesignTree) -> None:
    """See a circle through a design in between."""
    middle, outer = (settled(DesignTree.new(name, 1.0)) for name in ("Middle", "Outer"))
    middle.lay(tree)
    outer.lay(middle)
    assert (outer.lays(tree), tree.lays(outer)) == (True, False)


def test_a_design_changes_hands_between_extensions(tree: DesignTree, registered: Callable[[Declarations], Addon]) -> None:
    """Keep nodes, values and links while a second extension offers the same designs."""
    stage, path = measured()
    node = tree.add(stage.name)
    node.controls[path] = 0.02
    settled(tree.follow(node, path, tree.add("field_value")))
    before = type(tree)
    registered((shared_definitions(packaged_listing),))
    held = bpy.data.node_groups["Wall"]
    assert isinstance(held, DesignTree)
    assert type(held) is not before
    (stood,) = (found for found in held.nodes if isinstance(found, StageNode) and found.stage == stage.name)
    assert (stood.controls[path], [socket.identifier for socket in stood.inputs if socket.is_linked]) == (pytest.approx(0.02), [path])


def test_a_design_reopens_with_its_shared_designs(tree: DesignTree, blend_file: BlendFile) -> None:
    """Keep the inputs of a laid design, the value held there and the link behind it in the file."""
    wall = settled(DesignTree.new("North Wall", 1.0))
    shared_field(tree, "Heat", 900.0)
    shared_field(tree, "Soot", 0.2)
    laid = wall.lay(tree)
    settled(laid.vary({"Heat": 1310.0}))
    settled(wall.follow(laid, "Soot", wall.add("field_value")))
    tree.use_fake_user = wall.use_fake_user = True
    before, name = [(socket.name, socket.identifier, socket.is_linked) for socket in laid.inputs], laid.name
    blend_file.reload()
    opened = bpy.data.node_groups["North Wall"].nodes[name]
    assert isinstance(opened, GroupNode)
    assert [(socket.name, socket.identifier, socket.is_linked) for socket in opened.inputs] == before
    assert dict(opened.varied) == {"Heat": 1310.0}


def test_nodes_give_back_the_design_they_were_placed_from(tree: DesignTree, library: MaterialLibrary) -> None:
    """State the same text after a round through nodes, change one node for one edit, and show the very image an edit hands in, where a copy would miss the next stroke."""
    stage, path = measured()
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

    image = bpy.data.images.new("Damage", 8, 8, float_buffer=True)
    settled(tree.edit(library, {"fields.damage": {"stage": "field_picture", "picture": image}}))
    (node,) = (node for node in tree.nodes if isinstance(node, StageNode) and node.stage == "field_picture")
    assert [slot.image for slot in node.pictures if slot.image] == [image]
