"""Read geometry attributes in a shader."""

from collections.abc import Mapping
from typing import Final

import bpy

from rasm.nodes.expressions.terms import Expr

# --- [VALUES] ---------------------------------------------------------------------------

_OUTPUTS: Final[Mapping[type[bpy.types.NodeSocket], str]] = {bpy.types.NodeSocketFloat: "Fac", bpy.types.NodeSocketVector: "Vector", bpy.types.NodeSocketColor: "Color"}

# --- [OPERATIONS] -----------------------------------------------------------------------


def geometry_attribute(name: str, kind: type[bpy.types.NodeSocket] = bpy.types.NodeSocketFloat, /) -> Expr:
    """Reads a geometry attribute as the socket type it feeds, zero where the geometry lacks it."""
    return Expr(kind=bpy.types.ShaderNodeAttribute, members={"attribute_type": "GEOMETRY", "attribute_name": name}, socket=_OUTPUTS[kind], socket_type=kind)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["geometry_attribute"]
