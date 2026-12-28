"""Live links: a node put on them, and the sockets they lead to through groups."""

from contextlib import ExitStack

import bpy

from rasm.addons.addon import Addon
from rasm.blender_host.scenes import passthrough_sockets
from rasm.nodes.groups.definitions import group_input, NodeGroup
from rasm.nodes.interfaces.panels import Interface
from rasm.nodes.interfaces.sockets import Socket
from rasm.nodes.trees.chains import Chain
from rasm.nodes.trees.editing import new_group, new_node, select_node
from rasm.nodes.trees.links import new_link
from rasm.nodes.trees.traversal import feeds, SocketOccurrence, upstream
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_a_group_put_on_links_takes_over_every_reader_and_goes_without_a_trace(addon: Addon) -> None:
    """Two nodes read a color, one of them over a muted link, which stays muted. A closed scope takes back the links, the space made for the node, the selection and the group."""
    tree = settled(new_group(bpy.types.CompositorNodeTree, "Composite"))
    source, first, second = (tree.nodes.new(kind.__name__) for kind in (bpy.types.CompositorNodeRGB, bpy.types.CompositorNodeViewer, bpy.types.CompositorNodeViewer))
    first.location.x = second.location.x = 200.0
    tree.links.new(source.outputs[0], first.inputs[0])
    settled(new_link(tree, source.outputs[0], second.inputs[0])).is_muted = True
    tree.nodes.active = first
    source.select, first.select, second.select = False, True, False
    inlet, outlet = (Socket(key=key, kind=bpy.types.NodeSocketColor) for key in ("inlet", "outlet"))
    group = settled(NodeGroup.of("color_filter", Interface(inputs=(inlet,), outputs=(outlet,)), {outlet.key: group_input(inlet)}, bpy.types.CompositorNodeTree))

    def wired() -> dict[bpy.types.Node | None, tuple[bpy.types.Node | None, bool]]:
        return {link.to_node: (link.from_node, link.is_muted) for link in tree.links}

    def state() -> tuple[object, ...]:
        return tuple(bpy.data.node_groups), tuple((node, node.location.x, node.select) for node in tree.nodes), tree.nodes.active, wired()

    before = state()
    with ExitStack() as scope:
        node = settled(group.insert(tree, addon.manifest.id, {inlet.key: (0.25, 0.5, 0.75, 1.0)}, after=source, scope=scope))
        settled(Chain(carries=lambda socket: isinstance(socket, bpy.types.NodeSocketColor)).insert(node, after=source, scope=scope))
        settled(select_node(node, scope=scope))
        assert wired() == {node: (source, False), first: (node, False), second: (node, True)}
        assert source.location.x < node.location.x < first.location.x == second.location.x
        assert tree.nodes.active == node
    assert state() == before


def test_a_socket_is_followed_through_each_instance_of_a_group() -> None:
    """Two nodes show one tree, and what enters the one is never read as the source of the other. A muted link leads nowhere."""
    child, tree = (settled(new_group(bpy.types.GeometryNodeTree, name)) for name in ("Relay", "Consumers"))
    passthrough_sockets(child, "Value", bpy.types.NodeSocketFloat)
    entry, leaving = settled(new_node(child, bpy.types.NodeGroupInput)), settled(new_node(child, bpy.types.NodeGroupOutput))
    leaving.is_active_output = True
    child.links.new(entry.outputs["Value"], leaving.inputs["Value"])
    sources = tuple(tree.nodes.new(bpy.types.ShaderNodeValue.__name__).outputs[0] for _ in range(2))
    instances = tuple(settled(new_node(tree, bpy.types.GeometryNodeGroup)) for _ in sources)
    for instance, source in zip(instances, sources, strict=True):
        instance.node_tree = child
        tree.links.new(source, instance.inputs["Value"])

    for follow in (upstream(), upstream(feeds((tree, child)))):
        for instance, source in zip(instances, sources, strict=True):
            path = (
                SocketOccurrence(instance.outputs["Value"]),
                SocketOccurrence(leaving.inputs["Value"], (instance,)),
                SocketOccurrence(entry.outputs["Value"], (instance,)),
                SocketOccurrence(instance.inputs["Value"]),
                SocketOccurrence(source),
            )
            assert [follow(place) for place in path] == [*((after,) for after in path[1:]), None]

    for link in tree.links:
        link.is_muted = True
    assert upstream()(SocketOccurrence(instances[0].inputs["Value"])) == ()
