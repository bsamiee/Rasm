"""Live provenance follows rewiring through each native group instance."""

import bpy

from rasm.blender_host.bench.scenes import passthrough_sockets
from rasm.nodes.trees.editing import created, new_group
from rasm.nodes.trees.links import linked_sockets
from rasm.nodes.trees.traversal import feeds, SocketOccurrence, upstream
from rasm.testing.outcomes import settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_upstream_follows_rewiring_and_keeps_group_instances_distinct() -> None:
    """Distinguish callers sharing one tree and follow rewired native links."""
    child = settled(new_group(bpy.types.GeometryNodeTree, "Relay"))
    passthrough_sockets(child, "Value", bpy.types.NodeSocketFloat)
    child_in = child.nodes.new(bpy.types.NodeGroupInput.__name__)
    child_out = settled(created(child, bpy.types.NodeGroupOutput))
    child_out.is_active_output = True
    child.links.new(child_in.outputs["Value"], child_out.inputs["Value"])

    tree = settled(new_group(bpy.types.GeometryNodeTree, "Consumers"))
    source_a, source_b, replacement = (tree.nodes.new(bpy.types.ShaderNodeValue.__name__).outputs[0] for _ in range(3))
    first, second = (settled(created(tree, bpy.types.GeometryNodeGroup)) for _ in range(2))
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
    link = settled(linked_sockets(tree, replacement, target.socket))
    assert live(target) == (SocketOccurrence(replacement),)
    assert snapshot(target) == (SocketOccurrence(source_a),)
    assert live(SocketOccurrence(second.inputs["Value"])) == (SocketOccurrence(source_b),)
    link.is_muted = True
    assert live(target) == ()
