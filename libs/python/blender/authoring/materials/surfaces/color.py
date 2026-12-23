"""Color transforms in shader graphs."""

from typing import Annotated

import bpy

from rasm.nodes.expressions.terms import Expr, vector, xyz
from rasm.nodes.graphs.groups import grouped

# --- [TYPES] ----------------------------------------------------------------------------

type ColorExpr = Annotated[Expr, bpy.types.NodeSocketColor]
type VectorExpr = Annotated[Expr, bpy.types.NodeSocketVector]

# --- [OPERATIONS] -----------------------------------------------------------------------


@grouped(kind=bpy.types.ShaderNodeTree)
def color_matrix(color: ColorExpr, red: VectorExpr, green: VectorExpr, blue: VectorExpr, gain: Expr) -> ColorExpr:
    """Shared shader group multiplying color by matrix rows and gain."""
    return vector("SCALE", xyz(*(vector("DOT_PRODUCT", color, row) for row in (red, green, blue))), gain)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["ColorExpr", "VectorExpr", "color_matrix"]
