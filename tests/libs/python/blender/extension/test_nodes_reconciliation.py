"""Node-graph reconciliation: modifier input stability across reorder, bystander preservation, nested panels, multi-input sort order, >63-byte `InterfaceKeys`, `MenuItems`, hash-guarded `Edited` (`Ramp`/`CurvePoints`), and `Generated` image reuse."""

from pathlib import Path

import bpy
from expression import Ok, Some
import numpy
from numpy.typing import NDArray
import pytest

from rasm.blender.data.ids.evaluation import attribute_values, meshed
from rasm.blender.data.ids.images import pixels
from rasm.blender.data.ids.ownership import Ownership, Saved
from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.data.rna.snapshots import assigned
from rasm.blender.nodes.addressing import InterfaceKeys, owned
from rasm.blender.nodes.content import CurvePoints, Ramp, Stop
from rasm.blender.nodes.graph import End, Graph, INPUTS, Link, Node
from rasm.blender.nodes.groups import executed, modified
from rasm.blender.nodes.images import Generated
from rasm.blender.nodes.interface import Interface, InterfacePanel, Socket
from rasm.blender.nodes.items import MenuItem, MenuItems
from rasm.blender.nodes.reconcile import made, NodeGroup
from rasm.blender.nodes.trees import tree_of
from rasm.blender.scene import shading
from rasm.blender.scene.baking import baked, Field
from rasm.blender.scene.deposition import deposition
from rasm.blender.scene.materials import surface, uv_frame
from rasm.blender.scene.surfaces import relief, SurfaceFields
from rasm.blender.scene.textures import Textured
from rasm.blender.scene.weathering import porous
from rasm.blender_host.bench.scenes import digest_node_tree, emission_plane
from rasm.blender_host.pixels import write_exr
from rasm.records.stores import content_hash
from rasm.testing.outcomes import settled

# --- [OPERATIONS] -----------------------------------------------------------------------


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


def _inputs_of(tree: bpy.types.NodeTree) -> dict[str, str]:
    return {item.name: item.identifier for item in tree.interface.items_tree if isinstance(item, bpy.types.NodeTreeInterfaceSocket) and item.in_out == "INPUT"}


def _triangle_vertices(obj: bpy.types.Object, depsgraph: bpy.types.Depsgraph) -> set[tuple[float, ...]]:
    with meshed(obj, depsgraph) as held:
        mesh = settled(held)
        (face,) = mesh.polygons
        return {tuple(mesh.vertices[index].co) for index in face.vertices}


def test_geometry_reconciliation_preserves_modifier_inputs_and_bystander_nodes(identity: Identity, scene: bpy.types.Scene) -> None:
    """Reordering and rewiring an owned Geometry Nodes group preserves modifier input identifiers, bystander user nodes, and evaluated vertices."""
    mesh = bpy.data.meshes.new("UnevenTriangle")
    mesh.from_pydata([(0, 0, 0), (2, 0, 0), (0, 4, 0)], [], [(0, 1, 2)])
    moving = bpy.data.objects.new("MovingTriangle", mesh)
    scene.collection.objects.link(moving)

    original = Socket(key="first", kind=bpy.types.NodeSocketVector, default_value=(1.0, 2.0, 3.0))
    alternate = Socket(key="second", kind=bpy.types.NodeSocketVector, default_value=(9.0, 8.0, 7.0))
    tree = settled(made(_translate_group((original, alternate), original.key), identity))

    bystander = tree.nodes.new(bpy.types.NodeFrame.__name__)
    bystander.label = "User's node"
    bystander_name = bystander.name
    initial_inputs = _inputs_of(tree)

    modifier = moving.modifiers.new("Translate", "NODES")
    assert isinstance(modifier, bpy.types.NodesModifier)
    modifier.node_group = tree
    translations = (("First", (4.0, -2.0, 8.0)), ("Second", (-3.0, 6.0, 2.0)))
    settled(assigned(modifier, {("properties", "inputs", initial_inputs[key], "value"): value for key, value in translations}))

    assert _triangle_vertices(moving, bpy.context.evaluated_depsgraph_get()) == {(4, -2, 8), (6, -2, 8), (4, 2, 8)}

    assert settled(made(_translate_group((alternate, original), alternate.key), identity)) == tree
    reconciled_inputs = _inputs_of(tree)
    assert list(reconciled_inputs) == ["Geometry", "Second", "First"]
    assert reconciled_inputs == initial_inputs
    assert tree.nodes[bystander_name].label == "User's node"
    assert _triangle_vertices(moving, bpy.context.evaluated_depsgraph_get()) == {(-3, 6, 2), (-1, 6, 2), (-3, 10, 2)}


def test_interface_keys_exceed_63_bytes_and_preserve_nested_panels_and_toggles(identity: Identity) -> None:
    """Nested panels retain their native toggle and long-keyed input on reconcile."""
    long_key = "nested_panel_socket_identifier_well_past_blender_sixty_three_byte_idprop_limit"

    inner = InterfacePanel(key="inner_panel", toggle=Some(True), inputs=(Socket(key=long_key, kind=bpy.types.NodeSocketFloat, default_value=0.25),))
    outer = InterfacePanel(key="outer_panel", closed=True, panels=(inner,))
    group = NodeGroup(
        key="deep_interface",
        name="Deep Interface",
        interface=Interface(outputs=(Socket(key="out", kind=bpy.types.NodeSocketFloat),), panels=(outer,)),
        graph=Graph(
            kind=bpy.types.GeometryNodeTree,
            nodes={INPUTS: Node(kind=bpy.types.NodeGroupInput), "out": Node(kind=bpy.types.NodeGroupOutput, members={"is_active_output": True})},
            links=(Link(source=End(node=INPUTS, socket=long_key), target=End(node="out", socket="out")),),
        ),
    )

    tree = settled(made(group, identity))
    keys = InterfaceKeys.of(tree, identity)
    outer_panel = settled(keys.item(outer.key, bpy.types.NodeTreeInterfacePanel))
    inner_panel = settled(keys.item(inner.key, bpy.types.NodeTreeInterfacePanel))
    value = settled(keys.item(long_key, bpy.types.NodeTreeInterfaceSocketFloat))
    (toggle,) = (item for item in inner_panel.interface_items if isinstance(item, bpy.types.NodeTreeInterfaceSocketBool) and item.is_panel_toggle)
    assert outer_panel.default_closed
    assert inner_panel.parent == outer_panel
    assert value.parent == inner_panel
    assert value.default_value == pytest.approx(0.25)
    assert toggle.default_value
    socket_ids = keys.sockets
    assert socket_ids[inner.key] == toggle.identifier

    assert settled(made(group, identity)) == tree
    reconciled = InterfaceKeys.of(tree, identity)
    assert reconciled.keys == keys.keys
    assert reconciled.sockets == socket_ids


def test_multi_input_link_sort_order_reconciles_top_to_bottom(identity: Identity) -> None:
    """Multi-input links on `GeometryNodeJoinGeometry` match declared source order and reverse cleanly on reconcile."""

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
        nodes = owned(tree, identity)
        by_node: dict[bpy.types.Node | None, str] = {node: key for key, node in nodes.items()}
        socket = nodes["join"].inputs["Geometry"]
        assert socket.links is not None
        links = sorted(socket.links, key=lambda link: link.multi_input_sort_id, reverse=True)
        return tuple(by_node[link.from_node] for link in links)

    tree = settled(made(join_group(("a", "b", "c")), identity))
    assert link_order(tree) == ("a", "b", "c")
    ordered = digest_node_tree(tree)

    settled(made(join_group(("c", "a", "b")), identity))
    assert link_order(tree) == ("c", "a", "b")
    assert digest_node_tree(tree) != ordered

    settled(made(join_group(("a", "b", "c")), identity))
    assert digest_node_tree(tree) == ordered


def test_menu_items_preserve_identifiers_and_edited_content_preserves_manual_edits(identity: Identity) -> None:
    """`MenuItems` retains item identifiers across reorder; `Ramp` and `CurvePoints` keep manual editor changes until the declared record hash changes."""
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
    tree = settled(made(build_group(original_order, ramp_v1, curves_v1), identity))
    nodes = owned(tree, identity)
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

    settled(made(build_group(reordered, ramp_v1, curves_v1), identity))
    expected_sockets = tuple((item.name, ids_before[item.name]) for item in reordered)
    assert menu_node.inputs is not None
    assert tuple((socket.name, socket.identifier) for socket in menu_node.outputs if isinstance(socket, bpy.types.NodeSocketBool)) == expected_sockets
    assert tuple((socket.name, socket.identifier) for socket in menu_node.inputs if isinstance(socket, bpy.types.NodeSocketFloat)) == expected_sockets
    menu_input = menu_node.inputs["Menu"]
    assert isinstance(menu_input, bpy.types.NodeSocketMenu)
    assert menu_input.default_value == second_item.name
    assert ramp_node.color_ramp.elements[1].position == pytest.approx(0.72, abs=1e-5)
    assert settled(CurvePoints.read(curve_node)).maps[0][1] == (0.5, 0.375)

    settled(made(build_group(reordered, ramp_v2, curves_v2), identity))
    assert len(ramp_node.color_ramp.elements) == 2
    assert settled(Ramp.read(ramp_node)).stops[0].color == pytest.approx((0.1, 0.1, 0.1), abs=1e-4)
    assert settled(CurvePoints.read(curve_node)).maps == curves_v2.maps


def test_generated_image_reuses_same_datablock_across_reconciles(identity: Identity) -> None:
    """`Generated` hashes content and OCIO cache ID so repeated reconciles invoke `plane()` once and reuse the packed image."""
    calls = 0
    plane = numpy.full((2, 2, 4), 0.5, dtype=numpy.float32)

    def make_plane() -> Ok[Some[NDArray[numpy.float32]]]:
        nonlocal calls
        calls += 1
        return Ok(Some(plane))

    gen = Generated(ownership=Ownership(kind=bpy.types.Image, key="gen_probe", saved=Saved.NEVER), content=content_hash(Generated, "probe", arrays=(plane,)), name="GenProbe", plane=make_plane)
    group = NodeGroup(key="gen_group", name="Gen Group", graph=Graph(kind=bpy.types.CompositorNodeTree, nodes={"img": Node(kind=bpy.types.CompositorNodeImage, content=Some(gen))}))

    tree = settled(made(group, identity))
    image_node = owned(tree, identity)["img"]
    assert isinstance(image_node, bpy.types.CompositorNodeImage)
    first_img = image_node.image
    assert first_img is not None
    assert first_img.packed_file is not None
    assert calls == 1

    settled(made(group, identity))
    reconciled_node = owned(tree, identity)["img"]
    assert isinstance(reconciled_node, bpy.types.CompositorNodeImage)
    assert reconciled_node.image == first_img
    assert calls == 1


def test_unlit_fields_keep_per_material_images_and_native_openpbr(identity: Identity, scene: bpy.types.Scene) -> None:
    """Rebuilding one material must preserve another material's texture bindings and the independent film and relief controls."""
    base, properties, direction, film, replacement = (bpy.data.images.new(label, 2, 2, float_buffer=True) for label in ("Color", "Surface", "Axis", "Film", "Alternate"))

    def authored(material: bpy.types.Material, color: bpy.types.Image) -> bpy.types.ShaderNodeTree:
        fields = SurfaceFields.sampled(color, properties, direction=direction, film=film, uv_map="Weave")
        normal, _ = relief(scene.unit_settings.scale_length, bump_m=fields.height_m)
        return settled(tree_of(settled(surface(material, fields.shader(normal=normal, inputs={"Specular IOR": 1.58}), identity))))

    first = bpy.data.materials.new("First")
    second = bpy.data.materials.new("Second")
    authored(first, base)
    untouched = authored(second, base)
    edited = authored(first, replacement)
    for tree, color in ((untouched, base), (edited, replacement)):
        assert {node.image for node in tree.nodes if isinstance(node, bpy.types.ShaderNodeTexImage)} == {color, properties, direction, film}
        assert {node.uv_map for node in tree.nodes if isinstance(node, bpy.types.ShaderNodeUVMap | bpy.types.ShaderNodeNormalMap)} == {"Weave"}
        output = next(node for node in tree.nodes if isinstance(node, bpy.types.ShaderNodeOutputMaterial) and node.is_active_output)
        shader = next(link.from_node for link in tree.links if link.to_node == output)
        assert isinstance(shader, bpy.types.ShaderNodeBsdfOpenPBR)
        assert shader.inputs is not None
        assert shader.inputs["Specular IOR"].default_value == pytest.approx(1.58)
        assert any(isinstance(link.from_node, bpy.types.ShaderNodeBump) and link.to_node == shader for link in tree.links)


def test_texture_set_retains_one_tiled_image_and_its_editable_bindings(identity: Identity, tmp_path: Path) -> None:
    """Selecting both tiles of a roughness map must bind one data image and round-trip the setup."""
    paths = tuple(tmp_path / f"Stone_Roughness.{tile}.exr" for tile in (1001, 1002))
    for path, roughness in zip(paths, (0.25, 0.65), strict=True):
        write_exr(path, numpy.full((4, 4, 3), roughness, dtype=numpy.float32))
    setup, _ = settled(Textured.from_paths(paths))
    tree = settled(tree_of(settled(shading.material(setup, identity))))
    assert settled(shading.stored(identity).read(tree)) == Some(setup)
    (image,) = (node.image for node in tree.nodes if isinstance(node, bpy.types.ShaderNodeTexImage))
    assert image is not None
    assert image.colorspace_settings.is_data
    assert {tile.number for tile in image.tiles} == {1001, 1002}
    assert any(isinstance(link.to_node, bpy.types.ShaderNodeBsdfOpenPBR) and link.to_socket is not None and link.to_socket.name == "Specular Roughness" for link in tree.links)


def test_bake_reads_named_uv_and_restores_shared_material(identity: Identity, scene: bpy.types.Scene) -> None:
    """A bake on a nonactive UV must leave the artist's shared mesh, material and render engine intact."""
    receiver, _ = emission_plane(scene, size=2.0, name="Receiver")
    mesh = receiver.data
    assert isinstance(mesh, bpy.types.Mesh)
    original = mesh.uv_layers.new(do_init=False)
    uv = mesh.uv_layers.new(do_init=False)
    assert uv is not None
    assert original is not None
    uv.uv.foreach_set("vector", (0.0, 0.0, 1.0, 0.0, 1.0, 1.0, 0.0, 1.0))
    mesh.uv_layers.active = original
    material = receiver.active_material
    assert material is not None
    before = digest_node_tree(settled(tree_of(material))), scene.render.engine
    target = bpy.data.images.new("Coordinates", 16, 16, float_buffer=True, is_data=True)
    coordinates, _ = uv_frame(uv.name)
    result = settled(baked(bpy.context, receiver, target, uv_map=uv.name, source=Field(identity=identity, value=coordinates)))
    plane = settled(pixels(result))
    extent = numpy.asarray(target.size)
    numpy.testing.assert_array_equal(numpy.floor(plane[..., :2] * extent), numpy.indices(plane.shape[:2])[::-1].transpose(1, 2, 0))
    assert receiver.material_slots[0].link == "DATA"
    assert receiver.active_material == material
    assert mesh.uv_layers.active == original
    assert (digest_node_tree(settled(tree_of(material))), scene.render.engine) == before


def test_deposited_mask_stays_on_receiver(identity: Identity, scene: bpy.types.Scene) -> None:
    """Moving a blocker changes live coverage, while committed coverage follows its receiver."""

    def panel(label: str, left: float, right: float, height: float) -> bpy.types.Object:
        mesh = bpy.data.meshes.new(label)
        mesh.from_pydata([(left, -1, height), (right, -1, height), (right, 1, height), (left, 1, height)], [], [(0, 1, 2, 3)])
        obj = bpy.data.objects.new(label, mesh)
        scene.collection.objects.link(obj)
        return obj

    wall = panel("Receiver", -1.0, 1.0, 0.0)
    wall.scale.z = 2.0
    source = panel("Source", -2.0, 2.0, 1.0)
    shield = panel("Shield", -2.0, 0.0, 0.5)
    settled(made(porous.group, identity))
    setup: dict[str, bpy.types.Object | tuple[float, ...] | float | str] = {"source": source, "blocker": shield, "reach": (0.0, 0.0, -2.0), "falloff": 1.0}
    modifier = settled(modified(deposition.group, wall, identity, setup | {"attribute": "exposure"}))
    tree = modifier.node_group
    assert isinstance(tree, bpy.types.GeometryNodeTree)

    def samples() -> tuple[float, ...]:
        with meshed(wall, bpy.context.evaluated_depsgraph_get(), preserve_all_data_layers=True) as held:
            return tuple(attribute_values(settled(held).attributes["exposure"]))

    assert samples() == pytest.approx((0.0, 0.5, 0.5, 0.0))
    with bpy.context.temp_override(active_object=wall, object=wall, selected_objects=[wall], selected_editable_objects=[wall]):
        settled(executed(tree, identity, setup | {"attribute": "deposit"}))
    shield.location.z = 1.0
    assert samples() == pytest.approx((0.5,) * 4)
    wall.location.x = 8.0
    assert samples() == pytest.approx((0.0,) * 4)
    assert isinstance(wall.data, bpy.types.Mesh)
    assert tuple(attribute_values(wall.data.attributes["deposit"])) == pytest.approx((0.0, 0.5, 0.5, 0.0))
