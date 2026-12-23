"""Live provenance follows rewiring through each native group instance."""

import bpy

from rasm.nodes.trees.traversal import feeds, SocketOccurrence, upstream

# --- [TESTS] ----------------------------------------------------------------------------


def test_upstream_follows_rewiring_and_keeps_group_instances_distinct() -> None:
    """Distinguish callers sharing one tree and follow rewired native links."""
    kind = bpy.types.GeometryNodeTree.__name__
    child = bpy.data.node_groups.new("Relay", kind)
    child.interface.new_socket(name="Value", in_out="INPUT", socket_type=bpy.types.NodeSocketFloat.__name__)
    child.interface.new_socket(name="Value", in_out="OUTPUT", socket_type=bpy.types.NodeSocketFloat.__name__)
    child_in = child.nodes.new(bpy.types.NodeGroupInput.__name__)
    child_out = child.nodes.new(bpy.types.NodeGroupOutput.__name__)
    child_out.is_active_output = True
    child.links.new(child_in.outputs["Value"], child_out.inputs["Value"])

    tree = bpy.data.node_groups.new("Consumers", kind)
    source_a, source_b, replacement = (tree.nodes.new(bpy.types.ShaderNodeValue.__name__).outputs[0] for _ in range(3))
    first, second = (tree.nodes.new(bpy.types.GeometryNodeGroup.__name__) for _ in range(2))
    first.node_tree = second.node_tree = child
    tree.links.new(source_a, first.inputs["Value"])
    tree.links.new(source_b, second.inputs["Value"])
    live, snapshot = upstream(), upstream(feeds((tree, child)))

    for instance, source in ((first, source_a), (second, source_b)):
        group = (instance,)
        exit_port = SocketOccurrence(child_out.inputs["Value"], group)
        entry_port = SocketOccurrence(child_in.outputs["Value"], group)
        caller = SocketOccurrence(instance.inputs["Value"])
        assert live(SocketOccurrence(instance.outputs["Value"])) == (exit_port,)
        assert live(exit_port) == (entry_port,)
        assert live(entry_port) == (caller,)
        assert live(caller) == (SocketOccurrence(source),)

    target = SocketOccurrence(first.inputs["Value"])
    link = tree.links.new(replacement, target.socket)
    assert live(target) == (SocketOccurrence(replacement),)
    assert snapshot(target) == (SocketOccurrence(source_a),)
    assert live(SocketOccurrence(second.inputs["Value"])) == (SocketOccurrence(source_b),)
    link.is_muted = True
    assert live(target) == ()
