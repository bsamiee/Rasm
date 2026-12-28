"""Recover native links when a group inserted between them is taken back out."""

from contextlib import ExitStack

import bpy

from rasm.addons.addon import Addon
from rasm.nodes.groups.definitions import group_input, NodeGroup
from rasm.nodes.interfaces.panels import Interface
from rasm.nodes.interfaces.sockets import Socket
from rasm.nodes.trees.chains import Chain
from rasm.nodes.trees.editing import new_group, select_node
from rasm.nodes.trees.links import new_link
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_insertion_restores_consumer_links_and_releases_unpublished_group(addon: Addon) -> None:
    """Restore original native links, one of them muted, when the scope unwinds after rewiring."""
    tree = settled(new_group(bpy.types.CompositorNodeTree, "Composite"))
    source, first, second = (tree.nodes.new(kind.__name__) for kind in (bpy.types.CompositorNodeRGB, bpy.types.CompositorNodeViewer, bpy.types.CompositorNodeViewer))
    first.location.x = second.location.x = 200.0
    tree.links.new(source.outputs[0], first.inputs[0])
    settled(new_link(tree, source.outputs[0], second.inputs[0])).is_muted = True
    tree.nodes.active = first
    source.select, first.select, second.select = False, True, False
    inlet, outlet = (Socket(key=key, kind=bpy.types.NodeSocketColor) for key in ("inlet", "outlet"))
    group = settled(NodeGroup.of("color_filter", Interface(inputs=(inlet,), outputs=(outlet,)), {outlet.key: group_input(inlet)}, bpy.types.CompositorNodeTree))
    groups = tuple(bpy.data.node_groups)

    with ExitStack() as scope:
        node = settled(group.insert(tree, addon.manifest.id, {inlet.key: (0.25, 0.5, 0.75, 1.0)}, after=source, scope=scope))
        settled(Chain(carries=lambda socket: isinstance(socket, bpy.types.NodeSocketColor)).insert(node, after=source, scope=scope))
        settled(select_node(node, scope=scope))
        assert {link.to_node: (link.from_node, link.is_muted) for link in tree.links} == {node: (source, False), first: (node, False), second: (node, True)}
        assert source.location.x < node.location.x < first.location.x == second.location.x
        assert tree.nodes.active == node

    assert tuple(bpy.data.node_groups) == groups
    assert tuple(tree.nodes) == (source, first, second)
    assert {link.to_socket: (link.from_socket, link.is_valid, link.is_muted) for link in tree.links} == {
        first.inputs[0]: (source.outputs[0], True, False),
        second.inputs[0]: (source.outputs[0], True, True),
    }
    assert first.location.x == second.location.x == 200.0
    assert tree.nodes.active == first
    assert tuple(node.select for node in tree.nodes) == (False, True, False)
