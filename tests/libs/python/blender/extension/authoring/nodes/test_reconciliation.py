"""Preserve editable nodes and interface values across graph revisions."""

from copy import replace
from typing import Annotated

import bpy
from expression import Ok, Some
import msgspec
import numpy
from numpy.typing import NDArray
import pytest

from rasm.addons.addon import Addon
from rasm.datablocks.evaluation.meshes import evaluated_mesh
from rasm.datablocks.ids.ownership import Ownership, Persistence
from rasm.datablocks.rna.writes import assigned
from rasm.image_data.generated import GeneratedImage
from rasm.image_data.pixels import read_pixels
from rasm.nodes.expressions.values import Expr, vector_math
from rasm.nodes.expressions.zones import Closure
from rasm.nodes.geometry.attributes import POSITION
from rasm.nodes.geometry.modifiers import attach_modifier
from rasm.nodes.groups.definitions import group_input, NodeGroup
from rasm.nodes.groups.graphs import End, Graph, INPUTS, Link, Node
from rasm.nodes.interfaces.menus import MenuItem, MenuItems
from rasm.nodes.interfaces.panels import Interface, InterfacePanel
from rasm.nodes.interfaces.sockets import Fixed, Socket
from rasm.nodes.settings.curves import CurvePoints
from rasm.nodes.settings.images import GeneratedImageSettings
from rasm.nodes.settings.ramps import ColorRamp, ColorStop
from rasm.nodes.trees.editing import new_group, new_node
from rasm.nodes.trees.keys import KeyedTree
from rasm.nodes.trees.links import endpoints
from rasm.nodes.trees.reconciliation import reconcile_tree
from rasm.records.hashes import content_hash
from rasm.testing.outcomes import settled

# --- [TYPES] ----------------------------------------------------------------------------


class _Mask(msgspec.Struct, frozen=True, kw_only=True):
    key: Annotated[str, Fixed]
    opacity: float = 1.0


class _Blend(msgspec.Struct, frozen=True, kw_only=True):
    masks: tuple[_Mask, ...]


# --- [OPERATIONS] -----------------------------------------------------------------------


def _inputs_of(tree: bpy.types.NodeTree) -> dict[str, str]:
    return {item.name: item.identifier for item in tree.interface.items_tree if isinstance(item, bpy.types.NodeTreeInterfaceSocket) and item.in_out == "INPUT"}


def _joined(tree: bpy.types.NodeTree, source: bpy.types.Node, outlet: str | int, target: bpy.types.Node, inlet: str | int) -> None:
    tree.links.new(source.outputs[outlet], target.inputs[inlet])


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
    grown = vector_math("SCALE", POSITION, amount)
    offset = grown if lift is None else vector_math("ADD", grown, (0.0, 0.0, lift))
    moved = Expr(kind=bpy.types.GeometryNodeSetPosition, inputs=(("Geometry", group_input(source)), ("Offset", offset)), socket="Geometry", socket_type=bpy.types.NodeSocketGeometry)
    return settled(NodeGroup.of("scaled_mesh", Interface(inputs=(source,), outputs=(result,)), {result.key: moved}, bpy.types.GeometryNodeTree))


def _lift_group(response: CurvePoints) -> NodeGroup:
    """Raises every point by the height of a curve input at one half."""
    source, result = (Socket(key=key, name="Geometry", kind=bpy.types.NodeSocketGeometry) for key in ("source", "result"))
    curve = Socket(key="response", kind=bpy.types.NodeSocketClosure, control=response)
    height = Closure(value=group_input(curve), arguments={"Value": 0.0}, results={"Value": 0.0})({"Value": 0.5})["Value"]
    offset = vector_math("SCALE", (0.0, 0.0, 1.0), height)
    lifted = Expr(kind=bpy.types.GeometryNodeSetPosition, inputs=(("Geometry", group_input(source)), ("Offset", offset)), socket="Geometry", socket_type=bpy.types.NodeSocketGeometry)
    return settled(NodeGroup.of("lifted_mesh", Interface(inputs=(source, curve), outputs=(result,)), {result.key: lifted}, bpy.types.GeometryNodeTree))


# --- [TESTS] ----------------------------------------------------------------------------


def test_removing_the_first_record_leaves_the_others_their_sockets_and_values(addon: Addon, scene: bpy.types.Scene) -> None:
    """Keep the value of a second mask on its own socket once the first is gone."""

    def blend_group(*masks: str) -> NodeGroup:
        interface = Interface.from_record(_Blend(masks=tuple(_Mask(key=key) for key in masks)))
        return NodeGroup(key="blend", name="Blend", interface=interface, graph=Graph(kind=bpy.types.CompositorNodeTree, nodes={}))

    tree = settled(blend_group("sky", "ground").install(addon.manifest.id))
    effect = scene.compositor_effects.new("Blend")
    effect.node_group = tree
    assert settled(KeyedTree.of(tree, addon.manifest.id).write(effect, {"masks_sky_opacity": 0.25, "masks_ground_opacity": 0.75}))

    settled(blend_group("ground").install(addon.manifest.id))
    keys = KeyedTree.of(tree, addon.manifest.id)
    assert tuple(keys.sockets.inputs) == ("masks_ground_opacity",)
    assert settled(keys.value(effect, "masks_ground_opacity")) == 0.75


def test_users_of_a_group_hold_the_curves_and_ramps_written_to_them(addon: Addon, scene: bpy.types.Scene) -> None:
    """Change a curve on a modifier that already runs a group, and a curve and a ramp on an effect, beside users that keep the default."""
    straight, bent = (CurvePoints(maps=(((0.0, 0.0), (0.5, middle), (1.0, 1.0)),)) for middle in (0.5, 0.125))
    mesh = bpy.data.meshes.new("Triangle")
    mesh.from_pydata([(0, 0, 0), (2, 0, 0), (0, 4, 0)], [], [(0, 1, 2)])
    items = tuple(bpy.data.objects.new(name, mesh) for name in ("Changed", "Kept"))
    for item in items:
        scene.collection.objects.link(item)
    changed, _ = (settled(attach_modifier(_lift_group(straight), item, addon.manifest.id)) for item in items)
    keys = settled(KeyedTree.used_by(changed, addon.manifest.id))
    assert settled(keys.write(changed, {"response": bent}))
    assert not settled(keys.write(changed, {"response": bent}))
    heights = [z for item in items for _, _, z in _triangle_vertices(item, bpy.context.evaluated_depsgraph_get())]
    assert heights == pytest.approx([0.125] * 3 + [0.5] * 3, abs=1e-5)

    ramp = ColorRamp(stops=(ColorStop(position=0.0, color=(0.25, 0.5, 0.75)), ColorStop(position=1.0, color=(1.0, 1.0, 1.0))))
    inputs = tuple(Socket(key=key, kind=bpy.types.NodeSocketClosure, control=control) for key, control in (("response", straight), ("tint", ColorRamp())))
    group = NodeGroup(key="toned", name="Toned", interface=Interface(inputs=inputs), graph=Graph(kind=bpy.types.CompositorNodeTree, nodes={}))
    first, second = (scene.compositor_effects.new(name) for name in ("First", "Second"))
    first.node_group = second.node_group = settled(group.install(addon.manifest.id))
    shown = settled(KeyedTree.used_by(first, addon.manifest.id))
    assert settled(shown.write(first, {"response": bent, "tint": ramp}))
    curves = [settled(shown.value(effect, "response")) for effect in (first, second)]
    assert [curve.maps for curve in curves if isinstance(curve, CurvePoints)] == [bent.maps, straight.maps]
    assert [settled(shown.value(effect, "tint")) for effect in (first, second)] == [ramp, ColorRamp()]


def test_artist_nodes_read_the_new_result_after_every_kind_of_edit(addon: Addon, scene: bpy.types.Scene) -> None:
    """Keep each step on its live node through a changed number, an inserted step and a removed one."""
    mesh = bpy.data.meshes.new("Triangle")
    mesh.from_pydata([(0, 0, 0), (2, 0, 0), (0, 4, 0)], [], [(0, 1, 2)])
    item = bpy.data.objects.new("Triangle", mesh)
    scene.collection.objects.link(item)
    tree = settled(_scale_group(2.0).install(addon.manifest.id))
    modifier = item.modifiers.new("Scale", "NODES")
    assert isinstance(modifier, bpy.types.NodesModifier)
    modifier.node_group = tree

    (moved,) = (node for node in tree.nodes if isinstance(node, bpy.types.GeometryNodeSetPosition))
    (scale,) = (node for node in tree.nodes if isinstance(node, bpy.types.ShaderNodeVectorMath))
    (output,) = (node for node in tree.nodes if isinstance(node, bpy.types.NodeGroupOutput))
    placed = settled(new_node(tree, bpy.types.GeometryNodeTransform))
    assert placed.inputs is not None
    translation = placed.inputs["Translation"]
    assert isinstance(translation, bpy.types.NodeSocketVectorTranslation)
    translation.default_value = (10.0, 0.0, 0.0)
    _joined(tree, moved, "Geometry", placed, "Geometry")
    _joined(tree, placed, "Geometry", output, 0)

    settled(_scale_group(3.0).install(addon.manifest.id))
    assert _triangle_vertices(item, bpy.context.evaluated_depsgraph_get()) == {(10, 0, 0), (18, 0, 0), (10, 16, 0)}

    settled(_scale_group(4.0, lift=5.0).install(addon.manifest.id))
    assert _triangle_vertices(item, bpy.context.evaluated_depsgraph_get()) == {(10, 0, 5), (20, 0, 5), (10, 20, 5)}
    (lifted,) = (node for node in tree.nodes if isinstance(node, bpy.types.ShaderNodeVectorMath) and node != scale)
    reader = settled(new_node(tree, bpy.types.ShaderNodeVectorMath))
    _joined(tree, lifted, "Vector", reader, 0)

    settled(_scale_group(0.5).install(addon.manifest.id))
    assert _triangle_vertices(item, bpy.context.evaluated_depsgraph_get()) == {(10, 0, 0), (13, 0, 0), (10, 6, 0)}
    assert {node for node in tree.nodes if isinstance(node, bpy.types.GeometryNodeSetPosition | bpy.types.ShaderNodeVectorMath)} == {moved, scale, reader}
    (link,) = (wire for wire in tree.links if wire.to_node == reader)
    assert endpoints(link)[0] == scale


def test_adopted_nodes_give_way_to_the_graph_and_reroutes_last_as_long_as_their_link(addon: Addon) -> None:
    """Keep a reroute while its two sockets stay joined, and let a script replace the link of a node it takes over."""
    tree = settled(new_group(bpy.types.GeometryNodeTree, "Sum"))
    nodes = {"first": Node(kind=bpy.types.ShaderNodeValue), "sum": Node(kind=bpy.types.ShaderNodeMath)}
    joined = Graph(kind=bpy.types.GeometryNodeTree, nodes=nodes, links=(Link(source=End(node="first"), target=End(node="sum", socket=0)),))
    settled(reconcile_tree(joined, tree, addon.manifest.id))
    first, total = (KeyedTree.of(tree, addon.manifest.id).nodes[key] for key in ("first", "sum"))

    kept = settled(new_node(tree, bpy.types.NodeReroute))
    _joined(tree, first, 0, kept, 0)
    _joined(tree, kept, 0, total, 0)
    settled(reconcile_tree(joined, tree, addon.manifest.id))
    assert {endpoints(link)[0] for link in tree.links if link.to_node == total} == {kept}

    added = settled(new_node(tree, bpy.types.ShaderNodeValue))
    _joined(tree, added, 0, total, 0)
    settled(reconcile_tree(joined, tree, addon.manifest.id))
    assert {endpoints(link)[0] for link in tree.links if link.to_node == total} == {added}

    taken = replace(joined, nodes={**nodes, "second": Node(kind=bpy.types.ShaderNodeValue)}, links=(*joined.links, Link(source=End(node="second"), target=End(node="sum", socket=1))))
    settled(reconcile_tree(taken, tree, addon.manifest.id, adopt={"second": added}))
    assert KeyedTree.of(tree, addon.manifest.id).nodes["second"] == added
    assert {(endpoints(link)[0], endpoints(link)[3].identifier) for link in tree.links if link.to_node == total} == {(first, "Value"), (added, "Value_001")}


def test_geometry_reconciliation_preserves_modifier_inputs_and_bystander_nodes(addon: Addon, scene: bpy.types.Scene) -> None:
    """Preserve modifier bindings and artist nodes while changing evaluated vertices."""
    mesh = bpy.data.meshes.new("UnevenTriangle")
    mesh.from_pydata([(0, 0, 0), (2, 0, 0), (0, 4, 0)], [], [(0, 1, 2)])
    moving = bpy.data.objects.new("MovingTriangle", mesh)
    scene.collection.objects.link(moving)

    original = Socket(key="first", kind=bpy.types.NodeSocketVector, default_value=(1.0, 2.0, 3.0))
    alternate = Socket(key="second", kind=bpy.types.NodeSocketVector, default_value=(9.0, 8.0, 7.0))
    tree = settled(_translate_group((original, alternate), original.key).install(addon.manifest.id))

    bystander = tree.nodes.new(bpy.types.NodeFrame.__name__)
    bystander.label = "User's node"
    initial_inputs = _inputs_of(tree)

    modifier = moving.modifiers.new("Translate", "NODES")
    assert isinstance(modifier, bpy.types.NodesModifier)
    modifier.node_group = tree
    translations = (("First", (4.0, -2.0, 8.0)), ("Second", (-3.0, 6.0, 2.0)))
    settled(assigned(modifier, {("properties", "inputs", initial_inputs[key], "value"): value for key, value in translations}))

    assert _triangle_vertices(moving, bpy.context.evaluated_depsgraph_get()) == {(4, -2, 8), (6, -2, 8), (4, 2, 8)}

    assert settled(_translate_group((alternate, original), alternate.key).install(addon.manifest.id)) == tree
    reconciled_inputs = _inputs_of(tree)
    assert list(reconciled_inputs) == ["Geometry", "Second", "First"]
    assert reconciled_inputs == initial_inputs
    assert tree.nodes[bystander.name] == bystander
    assert bystander.label == "User's node"
    assert _triangle_vertices(moving, bpy.context.evaluated_depsgraph_get()) == {(-3, 6, 2), (-1, 6, 2), (-3, 10, 2)}


def test_interface_keys_exceed_63_bytes_and_preserve_nested_panels_and_toggles(addon: Addon) -> None:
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

    tree = settled(group.install(addon.manifest.id))
    keys = KeyedTree.of(tree, addon.manifest.id)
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
    assert settled(changed.install(addon.manifest.id)) == tree
    reconciled = KeyedTree.of(tree, addon.manifest.id)
    assert reconciled.sockets == socket_ids
    assert tuple(item.identifier for item in inner_panel.interface_items if isinstance(item, bpy.types.NodeTreeInterfaceSocketFloat)) == (other.identifier, value.identifier)
    (link,) = tree.links
    _, outlet, _, _ = endpoints(link)
    assert outlet.identifier == value.identifier


def test_multi_input_link_sort_order_reconciles_top_to_bottom(addon: Addon) -> None:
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
        nodes = KeyedTree.of(tree, addon.manifest.id).nodes
        by_node: dict[bpy.types.Node | None, str] = {node: key for key, node in nodes.items()}
        socket = nodes["join"].inputs["Geometry"]
        assert socket.links is not None
        links = sorted(socket.links, key=lambda link: link.multi_input_sort_id, reverse=True)
        return tuple(by_node[link.from_node] for link in links)

    tree = settled(join_group(("a", "b", "c")).install(addon.manifest.id))
    assert link_order(tree) == ("a", "b", "c")

    settled(join_group(("c", "a", "b")).install(addon.manifest.id))
    assert link_order(tree) == ("c", "a", "b")

    settled(join_group(("a", "b", "c")).install(addon.manifest.id))
    assert link_order(tree) == ("a", "b", "c")


@pytest.mark.parametrize("control", [CurvePoints(maps=(((0.0, 0.0), (1.0, 0.5)),), clip=(0.0, 0.0, 1.0, 1.0), handle=(("AUTO", "VECTOR"),)), ColorRamp()])
def test_saved_curves_and_ramps_read_back_equal(control: CurvePoints | ColorRamp) -> None:
    """Decode the same curve or ramp a file of a saved look holds."""
    assert msgspec.json.decode(msgspec.json.encode(control), type=type(control)) == control


def test_menu_items_preserve_identifiers_and_edited_content_preserves_manual_edits(addon: Addon) -> None:
    """Preserve manual ramp and curve edits until their declarations change."""
    first_item, second_item, third_item = MenuItem(name="First"), MenuItem(name="Second"), MenuItem(name="Third")
    ramp_v1 = ColorRamp(stops=(ColorStop(position=0.0, color=(0.0, 0.0, 0.0)), ColorStop(position=0.5, color=(0.5, 0.25, 0.0)), ColorStop(position=1.0, color=(1.0, 1.0, 1.0))))
    ramp_v2 = ColorRamp(stops=(ColorStop(position=0.0, color=(0.1, 0.1, 0.1)), ColorStop(position=1.0, color=(0.9, 0.9, 0.9))))
    curves_v1 = CurvePoints(maps=(((0.0, 0.0), (0.5, 0.75), (1.0, 1.0)),))
    curves_v2 = CurvePoints(maps=(((0.0, 0.0), (0.5, 0.125), (1.0, 1.0)),))

    def build_group(items: tuple[MenuItem, ...], ramp: ColorRamp, curves: CurvePoints) -> NodeGroup:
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
    tree = settled(build_group(original_order, ramp_v1, curves_v1).install(addon.manifest.id))
    nodes = KeyedTree.of(tree, addon.manifest.id).nodes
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

    settled(build_group(reordered, ramp_v1, curves_v1).install(addon.manifest.id))
    expected_sockets = tuple((item.name, ids_before[item.name]) for item in reordered)
    assert menu_node.inputs is not None
    assert tuple((socket.name, socket.identifier) for socket in menu_node.outputs if isinstance(socket, bpy.types.NodeSocketBool)) == expected_sockets
    assert tuple((socket.name, socket.identifier) for socket in menu_node.inputs if isinstance(socket, bpy.types.NodeSocketFloat)) == expected_sockets
    menu_input = menu_node.inputs["Menu"]
    assert isinstance(menu_input, bpy.types.NodeSocketMenu)
    assert menu_input.default_value == second_item.name
    assert ramp_node.color_ramp.elements[1].position == pytest.approx(0.72, abs=1e-5)
    assert curve_node.mapping.curves[0].points[1].location.to_tuple() == (0.5, 0.375)

    settled(build_group(reordered, ramp_v2, curves_v2).install(addon.manifest.id))
    assert len(ramp_node.color_ramp.elements) == 2
    assert tuple(ramp_node.color_ramp.elements[0].color) == pytest.approx((0.1, 0.1, 0.1, 1.0))
    assert tuple(point.location.to_tuple() for point in curve_node.mapping.curves[0].points) == curves_v2.maps[0]


def test_generated_image_reuses_same_datablock_across_reconciles(addon: Addon) -> None:
    """Reuse one packed image without re-evaluating its source plane."""
    calls = 0
    plane = numpy.array([[[0.125, 0.5, 1.25, 1.0], [0.0, 0.5, 0.75, 1.0]], [[1.0, 0.25, 0.375, 1.0], [0.625, 1.25, 0.0, 1.0]]], dtype=numpy.float32)

    def make_plane() -> Ok[Some[NDArray[numpy.float32]]]:
        nonlocal calls
        calls += 1
        return Ok(Some(plane))

    gen = GeneratedImage(
        ownership=Ownership(kind=bpy.types.Image, key="gen_probe", persistence=Persistence.RUNTIME), content=content_hash(GeneratedImage, "probe", arrays=(plane,)), name="GenProbe", pixels=make_plane
    )
    group = NodeGroup(
        key="gen_group", name="Gen Group", graph=Graph(kind=bpy.types.CompositorNodeTree, nodes={"img": Node(kind=bpy.types.CompositorNodeImage, content=Some(GeneratedImageSettings(image=gen)))})
    )

    tree = settled(group.install(addon.manifest.id))
    image_node = KeyedTree.of(tree, addon.manifest.id).nodes["img"]
    assert isinstance(image_node, bpy.types.CompositorNodeImage)
    first_img = image_node.image
    assert first_img is not None
    assert first_img.packed_file is not None
    numpy.testing.assert_array_equal(settled(read_pixels(first_img)), plane)

    settled(group.install(addon.manifest.id))
    reconciled_node = KeyedTree.of(tree, addon.manifest.id).nodes["img"]
    assert isinstance(reconciled_node, bpy.types.CompositorNodeImage)
    assert reconciled_node.image == first_img
    assert calls == 1
