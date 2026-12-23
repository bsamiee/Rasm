"""Infer native interface sockets and retain unconnected menu defaults."""

from enum import StrEnum
from typing import Annotated

import bpy
import msgspec

from rasm.addons.lifecycle.identity import Identity
from rasm.nodes.graphs.groups import grouped
from rasm.nodes.trees.links import endpoints
from rasm.nodes.trees.reconciliation import install_group
from rasm.testing.outcomes import settled

# --- [FIXTURES] -------------------------------------------------------------------------


class Interpolation(StrEnum):
    """Declare a menu sourced from enum annotations."""

    NEAREST = "nearest"
    LINEAR = "linear"


# --- [TESTS] ----------------------------------------------------------------------------


def test_grouped_anchors_the_enum_menu_and_builds_a_factor_output(identity: Identity) -> None:
    """Install enum metadata, a menu anchor, and a factor output from annotations."""

    @grouped(kind=bpy.types.GeometryNodeTree)
    def sampling(_mode: Annotated[Interpolation | None, msgspec.Meta(description="Interpolation method")] = Interpolation.LINEAR) -> Annotated[float, bpy.types.NodeSocketFloatFactor]:
        return 0.375

    tree = settled(install_group(sampling.group, identity.manifest.id))
    (port,) = (item for item in tree.interface.items_tree if isinstance(item, bpy.types.NodeTreeInterfaceSocketMenu))
    (factor,) = (item for item in tree.interface.items_tree if isinstance(item, bpy.types.NodeTreeInterfaceSocketFloatFactor))
    (switch,) = (node for node in tree.nodes if isinstance(node, bpy.types.GeometryNodeMenuSwitch))
    (output,) = (node for node in tree.nodes if isinstance(node, bpy.types.NodeGroupOutput) and node.is_active_output)
    result = output.inputs[0]
    assert isinstance(result, bpy.types.NodeSocketFloatFactor)
    assert switch.inputs is not None

    assert (port.in_out, port.default_value, port.description) == ("INPUT", "Linear", "Interpolation method")
    assert (factor.in_out, result.identifier, result.default_value) == ("OUTPUT", factor.identifier, 0.375)
    assert tuple(item.name for item in switch.enum_items) == ("Nearest", "Linear")
    (link,) = (wire for wire in tree.links if wire.to_socket == switch.inputs["Menu"])
    source, outlet, _, _ = endpoints(link)
    assert isinstance(source, bpy.types.NodeGroupInput)
    assert outlet.identifier == port.identifier
