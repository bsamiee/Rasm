"""Preserve editable nodes and interface values across graph revisions."""

from copy import replace

import bpy
from expression import Ok, Some
import numpy
from numpy.typing import NDArray
import pytest
from rasm.image_data.pixels.arrays import pixels

from rasm.addons.lifecycle.identity import Identity
from rasm.datablocks.evaluation.meshes import evaluated_mesh
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.rna.writes import assigned
from rasm.nodes.controls.curves import CurvePoints
from rasm.nodes.controls.images import Generated
from rasm.nodes.controls.ramps import Ramp, Stop
from rasm.nodes.expressions.placement import group_input
from rasm.nodes.expressions.terms import Expr, vector
from rasm.nodes.geometry.fields import POSITION
from rasm.nodes.graphs.groups import build_group
from rasm.nodes.graphs.topology import End, Graph, INPUTS, Link, Node, NodeGroup
from rasm.nodes.interfaces.declarations import Interface, InterfacePanel
from rasm.nodes.interfaces.keys import InterfaceKeys
from rasm.nodes.interfaces.menus import MenuItem, MenuItems
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.trees.editing import created, new_group
from rasm.nodes.trees.links import endpoints
from rasm.nodes.trees.ownership import owned
from rasm.nodes.trees.reconciliation import install_group, reconcile_tree
from rasm.records.hashes import content_hash
from rasm.testing.outcomes import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


def _inputs_of(tree: bpy.types.NodeTree) -> dict[str, str]:
    return {item.name: item.identifier for item in tree.interface.items_tree if isinstance(item, bpy.types.NodeTreeInterfaceSocket) and item.in_out == "INPUT"}


def _triangle_vertices(obj: bpy.types.Object, depsgraph: bpy.types.Depsgraph) -> set[tuple[float, ...]]:
    with evaluated_mesh(obj, depsgraph) as held:
        mesh = settled(held)
        (face,) = mesh.polygons
        return {mesh.vertices[index].co.to_tuple() for index in face.vertices}


# --- [FIXTURES] -------------------------------------------------------------------------


def _translate_group(inputs: tuple[Socket, ...], offset: str) -> NodeGroup:
    source = Socket(key="source", name="Geometry", kind=bpy.types.NodeSocketGeometry)
    result = Socket(key="result", name="Geometry", kind=bpy.types.NodeSocketGeometry)
    return NodeGroup(
        key="translate_mesh",
        name="Translate mesh",
        interface=Interface(inputs=(source, *inputs), outputs=(result,)),
        graph=Graph(
            kind=bpy.types.GeometryNodeTree,
            nodes={
                INPUTS: Node(kind=bpy.types.NodeGroupInput),
                "offset": Node(kind=bpy.types.GeometryNodeTransform),
                "output": Node(kind=bpy.types.NodeGroupOutput, members={"is_active_output": True}),
            },
            links=(
                Link(source=End(node=INPUTS, socket=source.key), target=End(node="offset", socket="Geometry")),
                Link(source=End(node=INPUTS, socket=offset), target=End(node="offset", socket="Translation")),
                Link(source=End(node="offset", socket="Geometry"), target=End(node="output", socket=result.key)),
            ),
        ),
    )


def _scale_group(amount: float, lift: float | None = None) -> NodeGroup:
    """Moves every point by a multiple of its position, and up by a lift when one is given."""
    source, result = (Socket(key=key, name="Geometry", kind=bpy.types.NodeSocketGeometry) for key in ("source", "result"))
    grown = vector("SCALE", POSITION, amount)
    offset = grown if lift is None else vector("ADD", grown, (0.0, 0.0, lift))
    moved = Expr(kind=bpy.types.GeometryNodeSetPosition, inputs=(("Geometry", group_input(source)), ("Offset", offset)), socket="Geometry", socket_type=bpy.types.NodeSocketGeometry)
    return settled(build_group("scaled_mesh", Interface(inputs=(source,), outputs=(result,)), {result.key: moved}, bpy.types.GeometryNodeTree))


# --- [TESTS] ----------------------------------------------------------------------------


def test_artist_nodes_read_the_new_result_after_every_kind_of_edit(identity: Identity, scene: bpy.types.Scene) -> None:
    """Keep each step on its live node through a changed number, an inserted step and a removed one."""
    mesh = bpy.data.meshes.new("Triangle")
    mesh.from_pydata([(0, 0, 0), (2, 0, 0), (0, 4, 0)], [], [(0, 1, 2)])
    item = bpy.data.objects.new("Triangle", mesh)
    scene.collection.objects.link(item)
    tree = settled(install_group(_scale_group(2.0), identity.manifest.id))
    modifier = item.modifiers.new("Scale", "NODES")
    assert isinstance(modifier, bpy.types.NodesModifier)
    modifier.node_group = tree

    (moved,) = (node for node in tree.nodes if isinstance(node, bpy.types.GeometryNodeSetPosition))
    (scale,) = (node for node in tree.nodes if isinstance(node, bpy.types.ShaderNodeVectorMath))
    (output,) = (node for node in tree.nodes if isinstance(node, bpy.types.NodeGroupOutput))
    placed = settled(created(tree, bpy.types.GeometryNodeTransform))
    translation = placed.inputs["Translation"]
    assert isinstance(translation, bpy.types.NodeSocketVector)
    translation.default_value = (10.0, 0.0, 0.0)
    tree.links.new(moved.outputs["Geometry"], placed.inputs["Geometry"])
    tree.links.new(placed.outputs["Geometry"], output.inputs[0])

    settled(install_group(_scale_group(3.0), identity.manifest.id))
    assert _triangle_vertices(item, bpy.context.evaluated_depsgraph_get()) == {(10, 0, 0), (18, 0, 0), (10, 16, 0)}

    settled(install_group(_scale_group(4.0, lift=5.0), identity.manifest.id))
    assert _triangle_vertices(item, bpy.context.evaluated_depsgraph_get()) == {(10, 0, 5), (20, 0, 5), (10, 20, 5)}
    (lifted,) = (node for node in tree.nodes if isinstance(node, bpy.types.ShaderNodeVectorMath) and node != scale)
    reader = settled(created(tree, bpy.types.ShaderNodeVectorMath))
    tree.links.new(lifted.outputs["Vector"], reader.inputs[0])

    settled(install_group(_scale_group(0.5), identity.manifest.id))
    assert _triangle_vertices(item, bpy.context.evaluated_depsgraph_get()) == {(10, 0, 0), (13, 0, 0), (10, 6, 0)}
    assert {node for node in tree.nodes if isinstance(node, bpy.types.GeometryNodeSetPosition | bpy.types.ShaderNodeVectorMath)} == {moved, scale, reader}
    (link,) = (wire for wire in tree.links if wire.to_node == reader)
    assert endpoints(link)[0] == scale


def test_adopted_nodes_give_way_to_the_graph_and_reroutes_last_as_long_as_their_link(identity: Identity) -> None:
    """Keep a reroute while its two sockets stay joined, and let a script replace the link of a node it takes over."""
    tree = settled(new_group(bpy.types.GeometryNodeTree, "Sum"))
    nodes = {"first": Node(kind=bpy.types.ShaderNodeValue), "sum": Node(kind=bpy.types.ShaderNodeMath)}
    joined = Graph(kind=bpy.types.GeometryNodeTree, nodes=nodes, links=(Link(source=End(node="first"), target=End(node="sum", socket=0)),))
    settled(reconcile_tree(joined, tree, identity.manifest.id))
    first, total = (owned(tree, identity.manifest.id)[key] for key in ("first", "sum"))

    kept = settled(created(tree, bpy.types.NodeReroute))
    tree.links.new(first.outputs[0], kept.inputs[0])
    tree.links.new(kept.outputs[0], total.inputs[0])
    settled(reconcile_tree(joined, tree, identity.manifest.id))
    assert {endpoints(link)[0] for link in tree.links if link.to_node == total} == {kept}

    added = settled(created(tree, bpy.types.ShaderNodeValue))
    tree.links.new(added.outputs[0], total.inputs[0])
    settled(reconcile_tree(joined, tree, identity.manifest.id))
    assert {endpoints(link)[0] for link in tree.links if link.to_node == total} == {added}

    taken = replace(joined, nodes={**nodes, "second": Node(kind=bpy.types.ShaderNodeValue)}, links=(*joined.links, Link(source=End(node="second"), target=End(node="sum", socket=1))))
    settled(reconcile_tree(taken, tree, identity.manifest.id, adopt={"second": added}))
    assert owned(tree, identity.manifest.id)["second"] == added
    assert {(endpoints(link)[0], endpoints(link)[3].identifier) for link in tree.links if link.to_node == total} == {(first, "Value"), (added, "Value_001")}


def test_geometry_reconciliation_preserves_modifier_inputs_and_bystander_nodes(identity: Identity, scene: bpy.types.Scene) -> None:
    """Preserve modifier bindings and artist nodes while changing evaluated vertices."""
    mesh = bpy.data.meshes.new("UnevenTriangle")
    mesh.from_pydata([(0, 0, 0), (2, 0, 0), (0, 4, 0)], [], [(0, 1, 2)])
    moving = bpy.data.objects.new("MovingTriangle", mesh)
    scene.collection.objects.link(moving)

    original = Socket(key="first", kind=bpy.types.NodeSocketVector, default_value=(1.0, 2.0, 3.0))
    alternate = Socket(key="second", kind=bpy.types.NodeSocketVector, default_value=(9.0, 8.0, 7.0))
    tree = settled(install_group(_translate_group((original, alternate), original.key), identity.manifest.id))

    bystander = tree.nodes.new(bpy.types.NodeFrame.__name__)
    bystander.label = "User's node"
    initial_inputs = _inputs_of(tree)

    modifier = moving.modifiers.new("Translate", "NODES")
    assert isinstance(modifier, bpy.types.NodesModifier)
    modifier.node_group = tree
    translations = (("First", (4.0, -2.0, 8.0)), ("Second", (-3.0, 6.0, 2.0)))
    settled(assigned(modifier, {("properties", "inputs", initial_inputs[key], "value"): value for key, value in translations}))

    assert _triangle_vertices(moving, bpy.context.evaluated_depsgraph_get()) == {(4, -2, 8), (6, -2, 8), (4, 2, 8)}

    assert settled(install_group(_translate_group((alternate, original), alternate.key), identity.manifest.id)) == tree
    reconciled_inputs = _inputs_of(tree)
    assert list(reconciled_inputs) == ["Geometry", "Second", "First"]
    assert reconciled_inputs == initial_inputs
    assert tree.nodes[bystander.name] == bystander
    assert bystander.label == "User's node"
    assert _triangle_vertices(moving, bpy.context.evaluated_depsgraph_get()) == {(-3, 6, 2), (-1, 6, 2), (-3, 10, 2)}


def test_interface_keys_exceed_63_bytes_and_preserve_nested_panels_and_toggles(identity: Identity) -> None:
    """Retain distinct long IDs through nested panel edits."""
    prefix = "nested_panel_socket_identifier_well_past_blender_sixty_three_byte_idprop_limit"
    strength = Socket(key=f"{prefix}_strength", name="Strength", kind=bpy.types.NodeSocketFloat, default_value=0.25)
    opacity = Socket(key=f"{prefix}_opacity", name="Opacity", kind=bpy.types.NodeSocketFloat, default_value=0.875)
    inner = InterfacePanel(key="inner_panel", toggle=Some(True), inputs=(strength, opacity))
    outer = InterfacePanel(key="outer_panel", closed=True, panels=(inner,))
    group = NodeGroup(
        key="deep_interface",
        name="Deep Interface",
        interface=Interface(outputs=(Socket(key="out", kind=bpy.types.NodeSocketFloat),), panels=(outer,)),
        graph=Graph(
            kind=bpy.types.GeometryNodeTree,
            nodes={INPUTS: Node(kind=bpy.types.NodeGroupInput), "out": Node(kind=bpy.types.NodeGroupOutput, members={"is_active_output": True})},
            links=(Link(source=End(node=INPUTS, socket=strength.key), target=End(node="out", socket="out")),),
        ),
    )

    tree = settled(install_group(group, identity.manifest.id))
    keys = InterfaceKeys.of(tree, identity.manifest.id)
    outer_panel = settled(keys.item(outer.key, bpy.types.NodeTreeInterfacePanel))
    inner_panel = settled(keys.item(inner.key, bpy.types.NodeTreeInterfacePanel))
    value = settled(keys.item(strength.key, bpy.types.NodeTreeInterfaceSocketFloat))
    other = settled(keys.item(opacity.key, bpy.types.NodeTreeInterfaceSocketFloat))
    (toggle,) = (item for item in inner_panel.interface_items if isinstance(item, bpy.types.NodeTreeInterfaceSocketBool) and item.is_panel_toggle)
    assert outer_panel.default_closed
    assert inner_panel.parent == outer_panel
    assert value.parent == other.parent == inner_panel
    assert (value.default_value, other.default_value) == (0.25, 0.875)
    assert value.identifier != other.identifier
    assert toggle.default_value
    socket_ids = keys.sockets
    assert socket_ids.inputs[inner.key] == toggle.identifier

    reordered = replace(inner, inputs=(opacity, strength))
    changed = replace(group, interface=replace(group.interface, panels=(replace(outer, panels=(reordered,)),)))
    assert settled(install_group(changed, identity.manifest.id)) == tree
    reconciled = InterfaceKeys.of(tree, identity.manifest.id)
    assert reconciled.sockets == socket_ids
    assert tuple(item.identifier for item in inner_panel.interface_items if isinstance(item, bpy.types.NodeTreeInterfaceSocketFloat)) == (other.identifier, value.identifier)
    (link,) = tree.links
    _, outlet, _, _ = endpoints(link)
    assert outlet.identifier == value.identifier


def test_multi_input_link_sort_order_reconciles_top_to_bottom(identity: Identity) -> None:
    """Reconcile native multi-input link order through two revisions."""

    def join_group(order: tuple[str, ...]) -> NodeGroup:
        return NodeGroup(
            key="join_order",
            name="Join Order",
            interface=Interface(outputs=(Socket(key="out", kind=bpy.types.NodeSocketGeometry),)),
            graph=Graph(
                kind=bpy.types.GeometryNodeTree,
                nodes={
                    "a": Node(kind=bpy.types.GeometryNodeMeshCube),
                    "b": Node(kind=bpy.types.GeometryNodeMeshUVSphere),
                    "c": Node(kind=bpy.types.GeometryNodeMeshCone),
                    "join": Node(kind=bpy.types.GeometryNodeJoinGeometry),
                    "out": Node(kind=bpy.types.NodeGroupOutput, members={"is_active_output": True}),
                },
                links=(
                    *(Link(source=End(node=name, socket="Mesh"), target=End(node="join", socket="Geometry")) for name in order),
                    Link(source=End(node="join", socket="Geometry"), target=End(node="out", socket="out")),
                ),
            ),
        )

    def link_order(tree: bpy.types.NodeTree) -> tuple[str, ...]:
        nodes = owned(tree, identity.manifest.id)
        by_node: dict[bpy.types.Node | None, str] = {node: key for key, node in nodes.items()}
        socket = nodes["join"].inputs["Geometry"]
        assert socket.links is not None
        links = sorted(socket.links, key=lambda link: link.multi_input_sort_id, reverse=True)
        return tuple(by_node[link.from_node] for link in links)

    tree = settled(install_group(join_group(("a", "b", "c")), identity.manifest.id))
    assert link_order(tree) == ("a", "b", "c")

    settled(install_group(join_group(("c", "a", "b")), identity.manifest.id))
    assert link_order(tree) == ("c", "a", "b")

    settled(install_group(join_group(("a", "b", "c")), identity.manifest.id))
    assert link_order(tree) == ("a", "b", "c")


def test_menu_items_preserve_identifiers_and_edited_content_preserves_manual_edits(identity: Identity) -> None:
    """Preserve manual ramp and curve edits until their declarations change."""
    first_item, second_item, third_item = MenuItem(name="First"), MenuItem(name="Second"), MenuItem(name="Third")
    ramp_v1 = Ramp(stops=(Stop(position=0.0, color=(0.0, 0.0, 0.0)), Stop(position=0.5, color=(0.5, 0.25, 0.0)), Stop(position=1.0, color=(1.0, 1.0, 1.0))))
    ramp_v2 = Ramp(stops=(Stop(position=0.0, color=(0.1, 0.1, 0.1)), Stop(position=1.0, color=(0.9, 0.9, 0.9))))
    curves_v1 = CurvePoints(maps=(((0.0, 0.0), (0.5, 0.75), (1.0, 1.0)),))
    curves_v2 = CurvePoints(maps=(((0.0, 0.0), (0.5, 0.125), (1.0, 1.0)),))

    def build_group(items: tuple[MenuItem, ...], ramp: Ramp, curves: CurvePoints) -> NodeGroup:
        return NodeGroup(
            key="content_probe",
            name="Content Probe",
            graph=Graph(
                kind=bpy.types.CompositorNodeTree,
                nodes={
                    "menu": Node(kind=bpy.types.GeometryNodeMenuSwitch, members={"data_type": "FLOAT"}, content=Some(MenuItems(items=items, selected=second_item))),
                    "ramp": Node(kind=bpy.types.ShaderNodeValToRGB, content=Some(ramp)),
                    "curve": Node(kind=bpy.types.ShaderNodeFloatCurve, content=Some(curves)),
                },
            ),
        )

    original_order = (first_item, second_item, third_item)
    reordered = (third_item, first_item, second_item)
    tree = settled(install_group(build_group(original_order, ramp_v1, curves_v1), identity.manifest.id))
    nodes = owned(tree, identity.manifest.id)
    menu_node = nodes["menu"]
    assert isinstance(menu_node, bpy.types.GeometryNodeMenuSwitch)
    assert menu_node.outputs is not None
    ids_before = {socket.name: socket.identifier for socket in menu_node.outputs if isinstance(socket, bpy.types.NodeSocketBool)}
    assert tuple(ids_before) == tuple(item.name for item in original_order)

    ramp_node = nodes["ramp"]
    assert isinstance(ramp_node, bpy.types.ShaderNodeValToRGB)
    assert ramp_node.color_ramp is not None
    ramp_node.color_ramp.elements[1].position = 0.72

    curve_node = nodes["curve"]
    assert isinstance(curve_node, bpy.types.ShaderNodeFloatCurve)
    assert curve_node.mapping is not None
    curve_node.mapping.curves[0].points[1].location.y = 0.375
    curve_node.mapping.update()

    settled(install_group(build_group(reordered, ramp_v1, curves_v1), identity.manifest.id))
    expected_sockets = tuple((item.name, ids_before[item.name]) for item in reordered)
    assert menu_node.inputs is not None
    assert tuple((socket.name, socket.identifier) for socket in menu_node.outputs if isinstance(socket, bpy.types.NodeSocketBool)) == expected_sockets
    assert tuple((socket.name, socket.identifier) for socket in menu_node.inputs if isinstance(socket, bpy.types.NodeSocketFloat)) == expected_sockets
    menu_input = menu_node.inputs["Menu"]
    assert isinstance(menu_input, bpy.types.NodeSocketMenu)
    assert menu_input.default_value == second_item.name
    assert ramp_node.color_ramp.elements[1].position == pytest.approx(0.72, abs=1e-5)
    assert curve_node.mapping.curves[0].points[1].location.to_tuple() == (0.5, 0.375)

    settled(install_group(build_group(reordered, ramp_v2, curves_v2), identity.manifest.id))
    assert len(ramp_node.color_ramp.elements) == 2
    assert tuple(ramp_node.color_ramp.elements[0].color) == pytest.approx((0.1, 0.1, 0.1, 1.0))
    assert tuple(point.location.to_tuple() for point in curve_node.mapping.curves[0].points) == curves_v2.maps[0]


def test_generated_image_reuses_same_datablock_across_reconciles(identity: Identity) -> None:
    """Reuse one packed image without re-evaluating its source plane."""
    calls = 0
    plane = numpy.array([[[0.125, 0.5, 1.25, 1.0], [0.0, 0.5, 0.75, 1.0]], [[1.0, 0.25, 0.375, 1.0], [0.625, 1.25, 0.0, 1.0]]], dtype=numpy.float32)

    def make_plane() -> Ok[Some[NDArray[numpy.float32]]]:
        nonlocal calls
        calls += 1
        return Ok(Some(plane))

    gen = Generated(
        ownership=Ownership(kind=bpy.types.Image, key="gen_probe", persistence=Persistence.RUNTIME), content=content_hash(Generated, "probe", arrays=(plane,)), name="GenProbe", plane=make_plane
    )
    group = NodeGroup(key="gen_group", name="Gen Group", graph=Graph(kind=bpy.types.CompositorNodeTree, nodes={"img": Node(kind=bpy.types.CompositorNodeImage, content=Some(gen))}))

    tree = settled(install_group(group, identity.manifest.id))
    image_node = owned(tree, identity.manifest.id)["img"]
    assert isinstance(image_node, bpy.types.CompositorNodeImage)
    first_img = image_node.image
    assert first_img is not None
    assert first_img.packed_file is not None
    numpy.testing.assert_array_equal(settled(pixels(first_img)), plane[::-1])

    settled(install_group(group, identity.manifest.id))
    reconciled_node = owned(tree, identity.manifest.id)["img"]
    assert isinstance(reconciled_node, bpy.types.CompositorNodeImage)
    assert reconciled_node.image == first_img
    assert calls == 1
