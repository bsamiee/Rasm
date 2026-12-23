"""Recover native links when compositor insertion fails after rewiring."""

from types import SimpleNamespace

import bpy
from expression import Error, Some
import pytest

from rasm.addons.lifecycle.identity import Identity
from rasm.compositing.effects import splice
from rasm.nodes.expressions.placement import group_input
from rasm.nodes.graphs.groups import build_group
from rasm.nodes.interfaces.declarations import Interface
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.trees.editing import new_group
from rasm.nodes.trees.links import linked_sockets
from rasm.records.faults import Fault, Outcome, Reason
from rasm.testing.outcomes import refused, settled

# --- [TESTS] ----------------------------------------------------------------------------


def test_splice_restores_consumer_links_and_releases_unpublished_group(identity: Identity, monkeypatch: pytest.MonkeyPatch) -> None:
    """Restore original native links when placement fails after rewiring."""
    tree = settled(new_group(bpy.types.CompositorNodeTree, "Composite"))
    source = tree.nodes.new(bpy.types.CompositorNodeRGB.__name__)
    first, second = (tree.nodes.new(bpy.types.CompositorNodeViewer.__name__) for _ in range(2))
    tree.links.new(source.outputs[0], first.inputs[0])
    settled(linked_sockets(tree, source.outputs[0], second.inputs[0])).is_muted = True
    tree.nodes.active = first
    source.select, first.select, second.select = False, True, False
    inlet = Socket(key="inlet", kind=bpy.types.NodeSocketColor)
    outlet = Socket(key="outlet", kind=bpy.types.NodeSocketColor)
    group = settled(build_group("color_filter", Interface(inputs=(inlet,), outputs=(outlet,)), {outlet.key: group_input(inlet)}, bpy.types.CompositorNodeTree))
    groups = tuple(bpy.data.node_groups)

    def reject_position(node: bpy.types.Node, _position: tuple[float, float]) -> Outcome[None]:
        assert {link.to_node: (link.from_node, link.is_muted) for link in tree.links} == {node: (source, False), first: (node, False), second: (node, True)}
        return Error(Fault.of(Reason.FAILED, node, member="location_absolute"))

    monkeypatch.setattr(splice, "LOCATION", SimpleNamespace(write=reject_position))

    refused(splice.inserted(tree, Some(source), (40.0, -20.0), group, identity), Reason.FAILED)

    assert tuple(bpy.data.node_groups) == groups
    assert tuple(tree.nodes) == (source, first, second)
    assert {link.to_socket: (link.from_socket, link.is_valid, link.is_muted) for link in tree.links} == {
        first.inputs[0]: (source.outputs[0], True, False),
        second.inputs[0]: (source.outputs[0], True, True),
    }
    assert tree.nodes.active == first
    assert tuple(node.select for node in tree.nodes) == (False, True, False)
