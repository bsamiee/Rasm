"""Group input and instance expressions."""

from collections.abc import Mapping

import bpy
from expression import Some

from rasm.nodes.expressions.terms import Expr, Term
from rasm.nodes.graphs.topology import INPUTS, NodeGroup
from rasm.nodes.interfaces.ports import Socket
from rasm.nodes.interfaces.sockets import StructureType
from rasm.records.fields import Identifier

# --- [OPERATIONS] -----------------------------------------------------------------------


def group_input(key: Identifier | Socket, socket_type: type[bpy.types.NodeSocket] = bpy.types.NodeSocketFloat, *, structure_type: StructureType = "AUTO") -> Expr:
    """Reads a Group Input output by its declaration or interface item key."""
    item, shape, structure = (key.key, key.refined, key.structure_type or "AUTO") if isinstance(key, Socket) else (key, socket_type, structure_type)
    return Expr(kind=bpy.types.NodeGroupInput, socket=item, socket_type=shape, structure_type=structure, key=Some(INPUTS))


def place_group(group: NodeGroup, inputs: Mapping[Identifier, Term], output: Identifier) -> Expr:
    """Places a group node pointed at the group over operands by input item key, read at one output item."""
    socket = {socket.key: socket for socket in group.interface.socket_items("OUTPUT")}[output]
    return Expr(kind=bpy.types.ShaderNodeGroup, inputs=tuple(inputs.items()), content=Some(group), socket=output, socket_type=socket.refined, structure_type=socket.structure_type or "AUTO")


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["group_input", "place_group"]
