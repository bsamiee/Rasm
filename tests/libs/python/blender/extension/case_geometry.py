"""Geometry Nodes reconciliation preserves modifier inputs and evaluates the selected layer after reopening."""

from pathlib import Path
from types import ModuleType

import bpy
from expression import Ok

from rasm.extension.data import Identity, instances, meshed, Registration, written
from rasm.extension.nodes import End, Graph, INPUTS, Interface, Link, made, Node, NodeGroup, Socket
from rasm.extension.render import view_layer_split

# --- [OPERATIONS] ------------------------------------------------------------------------


def transformed(inputs: tuple[Socket, ...], offset: str) -> NodeGroup:
    """Declares a translation node driven by the selected interface input."""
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


def inputs_of(tree: bpy.types.NodeTree) -> dict[str, str]:
    """Reads the ordered input names and modifier property addresses from Blender."""
    interface = tree.interface
    assert interface is not None
    return {item.name: item.identifier for item in interface.items_tree if isinstance(item, bpy.types.NodeTreeInterfaceSocket) and item.in_out == "INPUT"}


def triangle(obj: bpy.types.Object, depsgraph: bpy.types.Depsgraph) -> set[tuple[float, ...]]:
    """Read the single evaluated face by its linked vertices."""
    with meshed(obj, depsgraph) as held:
        assert isinstance(held, Ok), held
        (face,) = held.ok.polygons
        assert len(face.vertices) == 3
        return {tuple(held.ok.vertices[index].co) for index in face.vertices}


def run(addon: ModuleType, artifacts: Path) -> None:
    """Rewire an owned node group and prove geometry and layer isolation after load."""
    scene = bpy.context.scene
    assert scene is not None
    kept = bpy.data.collections.new("Geometric witness")
    excluded = bpy.data.collections.new("Layer exclusion witness")
    scene.collection.children.link(kept)
    scene.collection.children.link(excluded)
    mesh = bpy.data.meshes.new("Uneven triangle")
    mesh.from_pydata([(0, 0, 0), (2, 0, 0), (0, 4, 0)], [], [(0, 1, 2)])
    moving = bpy.data.objects.new("Moving triangle", mesh)
    other = bpy.data.objects.new("Excluded triangle", mesh)
    kept.objects.link(moving)
    excluded.objects.link(other)
    original = Socket(key="first", kind=bpy.types.NodeSocketVector, default_value=(1.0, 2.0, 3.0))
    alternate = Socket(key="second", kind=bpy.types.NodeSocketVector, default_value=(9.0, 8.0, 7.0))
    desired = transformed((original, alternate), "first")
    read = Identity.read(addon.__name__)
    assert isinstance(read, Ok), read
    identity = read.ok
    created = made(desired, identity)
    assert isinstance(created, Ok), created
    tree = created.ok
    bystander = tree.nodes.new(bpy.types.NodeFrame.__name__)
    bystander.label = "User's node"
    bystander_name = bystander.name
    inputs = inputs_of(tree)
    modifier = moving.modifiers.new("Translate", "NODES")
    assert isinstance(modifier, bpy.types.NodesModifier)
    modifier.node_group = tree
    for key, translation in (("First", (4.0, -2.0, 8.0)), ("Second", (-3.0, 6.0, 2.0))):
        socket = modifier.path_resolve(f"properties.inputs.{inputs[key]}")
        assert isinstance(socket, bpy.types.bpy_struct)
        assert isinstance(written(socket, ("value",), translation), Ok)
    assert triangle(moving, bpy.context.evaluated_depsgraph_get()) == {(4, -2, 8), (6, -2, 8), (4, 2, 8)}

    assert made(transformed((alternate, original), "second"), identity) == Ok(tree)
    reconciled = inputs_of(tree)
    assert list(reconciled) == ["Geometry", "Second", "First"]
    assert reconciled == inputs
    assert tree.nodes[bystander_name].label == "User's node"
    expected = {(-3, 6, 2), (-1, 6, 2), (-3, 10, 2)}
    assert triangle(moving, bpy.context.evaluated_depsgraph_get()) == expected

    with Registration(addon.__name__, (view_layer_split,)).opened() as enabled:
        assert isinstance(enabled, Ok), enabled
        native = getattr(getattr(bpy.ops, enabled.ok.manifest.id), view_layer_split.key)
        assert native(others="exclude") == {"FINISHED"}
        assert native(others="exclude") == {"CANCELLED"}

    destination = artifacts / "isolated_geometry.blend"
    assert bpy.ops.wm.save_as_mainfile(filepath=str(destination)) == {"FINISHED"}
    assert bpy.ops.wm.open_mainfile(filepath=str(destination)) == {"FINISHED"}

    scene = bpy.context.scene
    assert scene is not None
    with bpy.context.temp_override(scene=scene, view_layer=scene.view_layers["Geometric witness"]):
        depsgraph = bpy.context.evaluated_depsgraph_get()
        assert {item.source.name for item in instances(depsgraph)} == {"Moving triangle"}
        assert triangle(bpy.data.objects["Moving triangle"], depsgraph) == expected
    with bpy.context.temp_override(scene=scene, view_layer=scene.view_layers["Layer exclusion witness"]):
        depsgraph = bpy.context.evaluated_depsgraph_get()
        assert {item.source.name for item in instances(depsgraph)} == {"Excluded triangle"}
        assert triangle(bpy.data.objects["Excluded triangle"], depsgraph) == {(0, 0, 0), (2, 0, 0), (0, 4, 0)}
