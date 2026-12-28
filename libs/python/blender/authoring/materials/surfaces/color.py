"""Color transforms in shader graphs."""

from typing import Annotated

import bpy

from rasm.nodes.expressions.values import combine_xyz, Expr, vector_math
from rasm.nodes.groups.functions import node_group

# --- [TYPES] ----------------------------------------------------------------------------

type ColorExpr = Annotated[Expr, bpy.types.NodeSocketColor]
type VectorExpr = Annotated[Expr, bpy.types.NodeSocketVector]

# --- [OPERATIONS] -----------------------------------------------------------------------


@node_group(bpy.types.ShaderNodeTree)
def color_matrix(color: ColorExpr, red: VectorExpr, green: VectorExpr, blue: VectorExpr, gain: Expr) -> ColorExpr:
    """Shared shader group multiplying color by matrix rows and gain."""
    return vector_math("SCALE", combine_xyz(*(vector_math("DOT_PRODUCT", color, row) for row in (red, green, blue))), gain)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ColorExpr", "VectorExpr", "color_matrix"]
