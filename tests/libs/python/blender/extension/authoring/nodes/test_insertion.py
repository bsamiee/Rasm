"""Put a group between nodes that are already linked, and take it back out."""

from contextlib import ExitStack

import bpy
from expression import Some

from rasm.addons.addon import Addon
from rasm.nodes.groups.definitions import group_input, NodeGroup
from rasm.nodes.interfaces.panels import Interface
from rasm.nodes.interfaces.sockets import Socket
from rasm.nodes.trees.editing import new_group
from rasm.nodes.trees.insertion import insert_group, insert_on_links, select_node
from rasm.nodes.trees.links import new_link
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_inserted_group_takes_over_every_reader_and_leaves_no_trace_once_undone(addon: Addon) -> None:
    """Route both readers of a color through a group, one of them over a muted link, then unwind the edit."""
    tree = settled(new_group(bpy.types.CompositorNodeTree, "Composite"))
    source: bpy.types.Node = tree.nodes.new(bpy.types.CompositorNodeRGB.__name__)
    first, second = (tree.nodes.new(bpy.types.CompositorNodeViewer.__name__) for _ in range(2))
    first.location.x = second.location.x = 200.0
    settled(new_link(tree, source.outputs[0], first.inputs[0]))
    settled(new_link(tree, source.outputs[0], second.inputs[0])).is_muted = True
    tree.nodes.active = first
    source.select, first.select, second.select = False, True, False
    inlet, outlet = (Socket(key=key, kind=bpy.types.NodeSocketColor) for key in ("inlet", "outlet"))
    group = settled(NodeGroup.of("color_filter", Interface(inputs=(inlet,), outputs=(outlet,)), {outlet.key: group_input(inlet)}, bpy.types.CompositorNodeTree))
    groups = tuple(bpy.data.node_groups)

    with ExitStack() as scope:
        node = settled(insert_group(tree, group, addon.manifest.id, {"inlet": (0.25, 0.5, 0.75, 1.0)}, after=source, scope=Some(scope)))
        settled(insert_on_links(source.outputs[0], node, scope=Some(scope)))
        settled(select_node(node, scope=Some(scope)))
        assert {link.to_node: (link.from_node, link.is_muted) for link in tree.links} == {node: (source, False), first: (node, False), second: (node, True)}
        assert source.location.x < node.location.x < first.location.x == second.location.x
        assert tree.nodes.active == node

    assert tuple(bpy.data.node_groups) == groups
    assert tuple(tree.nodes) == (source, first, second)
    assert {link.to_node: (link.from_node, link.is_muted) for link in tree.links} == {first: (source, False), second: (source, True)}
    assert first.location.x == second.location.x == 200.0
    assert tree.nodes.active == first
    assert tuple(node.select for node in tree.nodes) == (False, True, False)
