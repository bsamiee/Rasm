"""Definitions applied again to live trees, beside what a person added, changed and took away."""

from copy import replace
from functools import reduce
from itertools import permutations
from pathlib import Path

import bpy
from expression import Ok, Some
import numpy
from numpy.typing import NDArray
import pytest

from rasm.addons.addon import Addon
from rasm.blender_host.scenes import passthrough_sockets
from rasm.datablocks.evaluation.geometry import evaluated_mesh
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.rna.writes import write
from rasm.image_data.generated import GeneratedImage
from rasm.image_data.pixels import read_pixels
from rasm.nodes.expressions.values import Expr, Input, vector_math
from rasm.nodes.geometry.attributes import POSITION
from rasm.nodes.groups.definitions import group_input, NodeGroup
from rasm.nodes.groups.graphs import End, Graph, Link, Node
from rasm.nodes.interfaces.panels import Interface
from rasm.nodes.interfaces.sockets import Socket
from rasm.nodes.settings.curves import ColorRamp, ColorStop
from rasm.nodes.settings.images import GeneratedImageSettings
from rasm.nodes.trees.editing import new_group, new_node
from rasm.nodes.trees.keys import KeyedTree
from rasm.nodes.trees.links import endpoints
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.records.hashes import content_hash
from rasm.testing.outcomes import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _joined(tree: bpy.types.NodeTree, source: bpy.types.Node, outlet: str | int, target: bpy.types.Node, inlet: str | int) -> None:
    tree.links.new(source.outputs[outlet], target.inputs[inlet])


def _one[N: bpy.types.Node](tree: bpy.types.NodeTree, kind: type[N]) -> N:
    """Finds the only node of a class."""
    (node,) = (node for node in tree.nodes if isinstance(node, kind))
    return node


def _worn(scene: bpy.types.Scene, tree: bpy.types.NodeTree) -> bpy.types.Object:
    """Links a triangle with sides of three lengths that a tree changes."""
    mesh = bpy.data.meshes.new("Triangle")
    mesh.from_pydata([(0, 0, 0), (2, 0, 0), (0, 4, 0)], [], [(0, 1, 2)])
    item = bpy.data.objects.new("Triangle", mesh)
    scene.collection.objects.link(item)
    modifier = item.modifiers.new("Nodes", "NODES")
    assert isinstance(modifier, bpy.types.NodesModifier)
    modifier.node_group = tree
    return item


def _vertices(item: bpy.types.Object) -> set[tuple[float, ...]]:
    with evaluated_mesh(item, bpy.context.evaluated_depsgraph_get()) as held:
        return {vertex.co.to_tuple() for vertex in settled(held).vertices}


# --- [FIXTURES] -------------------------------------------------------------------------


def _moving(key: str, offset: Input) -> NodeGroup:
    """Moves every point of a mesh by an offset."""
    source, result = (Socket(key=side, kind=bpy.types.NodeSocketGeometry) for side in ("source", "result"))
    moved = Expr.of(bpy.types.GeometryNodeSetPosition, group_input(source), None, None, offset)
    return settled(NodeGroup.of(key, Interface(inputs=(source,), outputs=(result,)), {result.key: moved}, bpy.types.GeometryNodeTree))


def _scaling(amount: float, lift: float | None = None) -> NodeGroup:
    """Moves every point by a multiple of its position, and up by a lift when one is given."""
    grown = vector_math("SCALE", POSITION, amount)
    return _moving("scaled_mesh", grown if lift is None else vector_math("ADD", grown, (0.0, 0.0, lift)))


def _nested(**offsets: tuple[float, float, float]) -> NodeGroup:
    """Moves every point by the sum an inner group makes of its inputs, one for each offset."""
    first, *others = (Socket(key=key, kind=bpy.types.NodeSocketVector) for key in offsets)
    total, summed = reduce(lambda held, socket: vector_math("ADD", held, group_input(socket)), others, group_input(first)), Socket(key="total", kind=bpy.types.NodeSocketVector)
    inner = settled(NodeGroup.of("inner_offset", Interface(inputs=(first, *others), outputs=(summed,)), {summed.key: total}, bpy.types.GeometryNodeTree))
    return _moving("outer_offset", inner.node(offsets, summed.key))


# --- [TESTS] ----------------------------------------------------------------------------

# --- [NODES]


def test_artist_nodes_read_the_new_result_after_every_kind_of_edit(addon: Addon, scene: bpy.types.Scene) -> None:
    """Keep each step on its live node through a changed number, an inserted step and a removed one."""
    tree = settled(_scaling(2.0).install(addon.manifest.id))
    item = _worn(scene, tree)
    moved, scale, output = _one(tree, bpy.types.GeometryNodeSetPosition), _one(tree, bpy.types.ShaderNodeVectorMath), _one(tree, bpy.types.NodeGroupOutput)
    placed = settled(new_node(tree, bpy.types.GeometryNodeTransform))
    settled(write(placed, {'inputs["Translation"].default_value': (10.0, 0.0, 0.0)}))
    _joined(tree, moved, "Geometry", placed, "Geometry")
    _joined(tree, placed, "Geometry", output, 0)

    settled(_scaling(3.0).install(addon.manifest.id))
    assert _vertices(item) == {(10, 0, 0), (18, 0, 0), (10, 16, 0)}

    settled(_scaling(4.0, lift=5.0).install(addon.manifest.id))
    assert _vertices(item) == {(10, 0, 5), (20, 0, 5), (10, 20, 5)}
    (lifted,) = (node for node in tree.nodes if isinstance(node, bpy.types.ShaderNodeVectorMath) and node != scale)
    reader = settled(new_node(tree, bpy.types.ShaderNodeVectorMath))
    _joined(tree, lifted, "Vector", reader, 0)

    settled(_scaling(0.5).install(addon.manifest.id))
    assert _vertices(item) == {(10, 0, 0), (13, 0, 0), (10, 6, 0)}
    assert {node for node in tree.nodes if isinstance(node, bpy.types.GeometryNodeSetPosition | bpy.types.ShaderNodeVectorMath)} == {moved, scale, reader}
    assert [link.from_node for link in tree.links if link.to_node == reader] == [scale]


def test_a_value_and_a_cut_link_of_a_person_hold_until_the_definition_changes_them(addon: Addon, scene: bpy.types.Scene) -> None:
    """Change a number and then cut a link by hand, each kept through an update that leaves it alone and replaced by one that does not."""
    tree = settled(_scaling(2.0).install(addon.manifest.id))
    item, scale = _worn(scene, tree), _one(tree, bpy.types.ShaderNodeVectorMath)

    settled(write(scale, {'inputs["Scale"].default_value': 7.0}))
    settled(_scaling(2.0, lift=5.0).install(addon.manifest.id))
    assert _vertices(item) == {(0, 0, 5), (16, 0, 5), (0, 32, 5)}
    settled(_scaling(3.0).install(addon.manifest.id))
    assert _vertices(item) == {(0, 0, 0), (8, 0, 0), (0, 16, 0)}

    (offset,) = (link for link in tree.links if link.from_node == scale)
    tree.links.remove(offset)
    settled(_scaling(4.0).install(addon.manifest.id))
    assert _vertices(item) == {(0, 0, 0), (2, 0, 0), (0, 4, 0)}
    settled(_scaling(4.0, lift=5.0).install(addon.manifest.id))
    assert _vertices(item) == {(0, 0, 5), (10, 0, 5), (0, 20, 5)}


def test_a_ramp_a_person_changed_holds_until_its_definition_does(addon: Addon) -> None:
    """Move a stop by hand, then apply the definition with another node beside the ramp, and then with another ramp."""

    def toned(*positions: float, **others: Node) -> NodeGroup:
        ramp = ColorRamp(stops=tuple(ColorStop(position=position, color=(position, 0.0, 0.0)) for position in positions))
        return NodeGroup(key="toned", name="Toned", graph=Graph(kind=bpy.types.CompositorNodeTree, nodes={"ramp": Node(kind=bpy.types.ShaderNodeValToRGB, content=ramp), **others}))

    ramp = _one(settled(toned(0.0, 0.5, 1.0).install(addon.manifest.id)), bpy.types.ShaderNodeValToRGB).color_ramp
    assert ramp is not None
    ramp.elements[1].position = 0.75

    settled(toned(0.0, 0.5, 1.0, beside=Node(kind=bpy.types.ShaderNodeValue)).install(addon.manifest.id))
    assert [element.position for element in ramp.elements] == [0.0, 0.75, 1.0]
    settled(toned(0.25, 1.0).install(addon.manifest.id))
    assert [(element.position, element.color[0]) for element in ramp.elements] == [(0.25, 0.25), (1.0, 1.0)]


def test_an_image_a_program_computes_is_computed_once(addon: Addon) -> None:
    """An unchanged definition takes the packed image its node shows. Rows go in top first."""
    computed: list[NDArray[numpy.float32]] = []

    def plane() -> Ok[Some[NDArray[numpy.float32]]]:
        computed.append(numpy.insert(numpy.arange(12, dtype=numpy.float32).reshape(2, 2, 3) / 8.0, 3, 1.0, axis=-1))
        return Ok(Some(computed[-1]))

    ownership = Ownership(kind=bpy.types.Image, key="gradient", persistence=Persistence.RUNTIME)
    shown = GeneratedImageSettings(image=GeneratedImage(ownership=ownership, content=content_hash(GeneratedImage, "gradient"), name="Gradient", pixels=plane))
    group = NodeGroup(key="shown", name="Shown", graph=Graph(kind=bpy.types.CompositorNodeTree, nodes={"image": Node(kind=bpy.types.CompositorNodeImage, content=shown)}))
    image = _one(settled(group.install(addon.manifest.id)), bpy.types.CompositorNodeImage).image
    assert image is not None
    assert image.packed_file is not None
    numpy.testing.assert_array_equal(settled(read_pixels(image)), computed[0])

    assert _one(settled(group.install(addon.manifest.id)), bpy.types.CompositorNodeImage).image == image
    assert len(computed) == 1


# --- [GROUPS]


def test_a_group_made_by_hand_takes_the_change_of_a_script_and_keeps_that_of_its_artist(addon: Addon) -> None:
    """Read a group with a node whose class is gone, take it over as it stands, and let an artist and a script each change one number."""

    class Gone(bpy.types.Node):
        bl_idname = "GoneNode"
        bl_label = "Gone"

        def init(self, _context: bpy.types.Context) -> None:
            self.outputs.new(bpy.types.NodeSocketFloat.__name__, "Value")

    tree = settled(new_group(bpy.types.GeometryNodeTree, "Made by Hand"))
    passthrough_sockets(tree, "Value", bpy.types.NodeSocketFloat)
    entry, leaving, bend = (settled(new_node(tree, kind)) for kind in (bpy.types.NodeGroupInput, bpy.types.NodeGroupOutput, bpy.types.NodeReroute))
    scale, lift = (settled(new_node(tree, bpy.types.ShaderNodeMath)) for _ in range(2))
    bpy.utils.register_class(Gone)
    gone = tree.nodes.new(Gone.bl_idname)
    for source, target, inlet in ((entry, scale, 0), (scale, bend, 0), (bend, lift, 0), (gone, lift, 1), (lift, leaving, 0)):
        _joined(tree, source, 0, target, inlet)
    bpy.utils.unregister_class(Gone)

    held = settled(NodeGroup.read(tree, addon.manifest.id))
    assert held.graph.nodes[gone.name].kind is bpy.types.Node
    assert Link(source=End(node=scale.name, socket="Value"), target=End(node=lift.name, socket="Value"), muted=False) in held.graph.links
    settled(reconcile_tree(held, tree, addon.manifest.id, adopt={key: tree.nodes[key] for key in held.graph.nodes}))
    assert settled(NodeGroup.read(tree, addon.manifest.id)) == held

    settled(write(scale, {"inputs[1].default_value": 7.0}))
    stated = held.graph.nodes[lift.name]
    changed = replace(held.graph, nodes={**held.graph.nodes, lift.name: replace(stated, members={**stated.members, "operation": "SUBTRACT"})})
    settled(reconcile_tree(replace(held, graph=changed), tree, addon.manifest.id))
    now = settled(NodeGroup.read(tree, addon.manifest.id)).graph
    assert (now.nodes[scale.name].inputs["Value_001"], now.nodes[lift.name].members["operation"]) == (7.0, "SUBTRACT")
    assert {key for key, step in now.steps.items() if step != held.graph.steps[key]} == {scale.name, lift.name}
    assert len(tree.nodes) == 6


def test_one_group_opens_in_the_editor_of_every_kind_of_tree(addon: Addon) -> None:
    """Read a shader group that takes a color apart and puts it together, and give a shader, a geometry and a compositor tree the same."""
    tree = settled(new_group(bpy.types.ShaderNodeTree, "Swapped"))
    passthrough_sockets(tree, "Color", bpy.types.NodeSocketColor)
    kinds = (bpy.types.NodeGroupInput, bpy.types.ShaderNodeSeparateColor, bpy.types.ShaderNodeCombineColor, bpy.types.NodeGroupOutput)
    entry, apart, together, leaving = (settled(new_node(tree, kind)) for kind in kinds)
    for source, outlet, target, inlet in ((entry, 0, apart, 0), (apart, 2, together, 0), (apart, 1, together, 1), (apart, 0, together, 2), (together, 0, leaving, 0)):
        _joined(tree, source, outlet, target, inlet)
    group = settled(NodeGroup.read(tree, addon.manifest.id))
    for kind in (bpy.types.ShaderNodeTree, bpy.types.GeometryNodeTree, bpy.types.CompositorNodeTree):
        made = settled(settled(group.within(kind)).install(addon.manifest.id))
        assert type(made) is kind
        assert len(made.links) == len(tree.links)
        assert all(link.is_valid for link in made.links)


def test_a_persons_copy_of_an_inner_group_grows_with_its_definition_and_a_tree_of_their_own_stays(addon: Addon, scene: bpy.types.Scene) -> None:
    """Add an input to a group whose node a person made single-user, then again after they put another tree in its place."""
    tree = settled(_nested(right=(1.0, 0.0, 0.0)).install(addon.manifest.id))
    item, node = _worn(scene, tree), _one(tree, bpy.types.GeometryNodeGroup)
    assert node.node_tree is not None
    copy = node.node_tree.copy()
    node.node_tree = copy
    settled(_nested(right=(1.0, 0.0, 0.0), back=(0.0, 3.0, 0.0)).install(addon.manifest.id))
    assert node.node_tree == copy
    assert _vertices(item) == {(1, 3, 0), (3, 3, 0), (1, 7, 0)}

    own = settled(new_group(bpy.types.GeometryNodeTree, "Own"))
    node.node_tree = own
    settled(_nested(right=(1.0, 0.0, 0.0), back=(0.0, 3.0, 0.0), up=(0.0, 0.0, 2.0)).install(addon.manifest.id))
    assert node.node_tree == own


def test_a_group_of_a_library_stays_while_it_is_current_and_gives_way_once_it_is_older(addon: Addon, scene: bpy.types.Scene, tmp_path: Path) -> None:
    """Link the inner group from another file, then apply the definition it was saved from and one with another input."""
    tree = settled(_nested(right=(1.0, 0.0, 0.0)).install(addon.manifest.id))
    item, node = _worn(scene, tree), _one(tree, bpy.types.GeometryNodeGroup)
    saved, path = node.node_tree, str(tmp_path / "groups.blend")
    assert saved is not None
    bpy.data.libraries.write(path, {saved}, fake_user=True)
    assert bpy.ops.wm.link(directory=f"{path}/NodeTree/", filename=saved.name) == {"FINISHED"}
    linked = bpy.data.node_groups[saved.name, path]
    assert isinstance(linked, bpy.types.GeometryNodeTree)
    node.node_tree = linked
    bpy.data.node_groups.remove(saved)

    settled(_nested(right=(4.0, 0.0, 0.0)).install(addon.manifest.id))
    assert node.node_tree == linked
    assert _vertices(item) == {(4, 0, 0), (6, 0, 0), (4, 4, 0)}

    settled(_nested(right=(4.0, 0.0, 0.0), back=(0.0, 3.0, 0.0)).install(addon.manifest.id))
    assert node.node_tree is not None
    assert node.node_tree.library is None
    assert _vertices(item) == {(4, 3, 0), (6, 3, 0), (4, 7, 0)}


# --- [LINKS]


def test_a_calculation_between_two_grid_nodes_is_judged_with_every_link_above_it(addon: Addon, scene: bpy.types.Scene) -> None:
    """Turn a cube into a distance grid, work on the grid and turn it back into a mesh, whose input takes a grid alone."""
    result = Socket(key="result", kind=bpy.types.NodeSocketGeometry)
    grid = Expr.of(bpy.types.GeometryNodeMeshToSDFGrid, Expr.of(bpy.types.GeometryNodeMeshCube, (2.0, 2.0, 2.0)), 0.25)
    group = settled(NodeGroup.of("grown_cube", Interface(outputs=(result,)), {result.key: Expr.of(bpy.types.GeometryNodeGridToMesh, grid - 0.5)}, bpy.types.GeometryNodeTree))
    item = _worn(scene, settled(group.install(addon.manifest.id)))
    assert max(abs(lane) for vertex in _vertices(item) for lane in vertex) == pytest.approx(1.5, abs=0.125)


def test_adopted_nodes_give_way_to_the_graph_and_reroutes_last_as_long_as_their_link(addon: Addon) -> None:
    """Keep a reroute while its two sockets stay joined, and let a script replace the link of a node it takes over."""
    tree = settled(new_group(bpy.types.GeometryNodeTree, "Sum"))
    nodes = {"first": Node(kind=bpy.types.ShaderNodeValue), "sum": Node(kind=bpy.types.ShaderNodeMath)}
    joined = Graph(kind=bpy.types.GeometryNodeTree, nodes=nodes, links=(Link(source=End(node="first"), target=End(node="sum", socket=0)),))
    settled(reconcile_tree(joined, tree, addon.manifest.id))
    first, total = (KeyedTree.of(tree, addon.manifest.id).nodes[key] for key in nodes)

    def read() -> set[tuple[bpy.types.Node, str]]:
        return {(source, inlet.identifier) for source, _, target, inlet in map(endpoints, tree.links) if target == total}

    kept = settled(new_node(tree, bpy.types.NodeReroute))
    _joined(tree, first, 0, kept, 0)
    _joined(tree, kept, 0, total, 0)
    settled(reconcile_tree(joined, tree, addon.manifest.id))
    assert read() == {(kept, "Value")}

    added = settled(new_node(tree, bpy.types.ShaderNodeValue))
    _joined(tree, added, 0, total, 0)
    settled(reconcile_tree(joined, tree, addon.manifest.id))
    assert read() == {(added, "Value")}

    taken = replace(joined, nodes={**nodes, "second": Node(kind=bpy.types.ShaderNodeValue)}, links=(*joined.links, Link(source=End(node="second"), target=End(node="sum", socket=1))))
    settled(reconcile_tree(taken, tree, addon.manifest.id, adopt={"second": added}))
    assert KeyedTree.of(tree, addon.manifest.id).nodes["second"] == added
    assert read() == {(first, "Value"), (added, "Value_001")}


def test_meshes_join_in_the_order_a_definition_lists_them(addon: Addon) -> None:
    """Blender joins from the top link of a socket down and puts each new link on top. Each order replaces the one before it in one tree."""
    result, shapes = Socket(key="result", kind=bpy.types.NodeSocketGeometry), (bpy.types.GeometryNodeMeshCube, bpy.types.GeometryNodeMeshUVSphere, bpy.types.GeometryNodeMeshCone)
    for order in permutations(shapes):
        joined = Expr.of(bpy.types.GeometryNodeJoinGeometry, tuple(Expr.of(shape, socket="Mesh") for shape in order))
        tree = settled(settled(NodeGroup.of("joined", Interface(outputs=(result,)), {result.key: joined}, bpy.types.GeometryNodeTree)).install(addon.manifest.id))
        links = (link for link in tree.links if isinstance(link.to_node, bpy.types.GeometryNodeJoinGeometry))
        assert [type(link.from_node) for link in sorted(links, key=lambda link: link.multi_input_sort_id, reverse=True)] == list(order)
