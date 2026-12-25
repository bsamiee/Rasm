"""Matrix and transform expressions."""

from collections.abc import Mapping
from functools import reduce

import bpy

from rasm.nodes.expressions.terms import Expr, Scalar, Term

# --- [OPERATIONS] -----------------------------------------------------------------------


def matrix(cells: Mapping[tuple[int, int], Scalar], /) -> Expr:
    """Builds Combine Matrix of cells keyed by 1-based `(row, column)`, namespace elsewhere."""
    return Expr(
        kind=bpy.types.FunctionNodeCombineMatrix, inputs=tuple((f"Column {column} Row {row}", value) for (row, column), value in cells.items()), socket="Matrix", socket_type=bpy.types.NodeSocketMatrix
    )


def cell(source: Expr, row: int, column: int, /) -> Expr:
    """Reads one matrix entry by 1-based `(row, column)`."""
    return Expr.of(bpy.types.FunctionNodeSeparateMatrix, source, socket=f"Column {column} Row {row}")


def composed(first: Expr, /, *others: Expr) -> Expr:
    """Matrix product of matrix terms, the last applied first."""
    return reduce(lambda held, other: Expr.of(bpy.types.FunctionNodeMatrixMultiply, held, other, socket_type=bpy.types.NodeSocketMatrix), others, first)


def inverted(source: Expr, /) -> Expr:
    """Inverse of a matrix term, its `Invertible` output beside."""
    return Expr.of(bpy.types.FunctionNodeInvertMatrix, source, socket="Matrix", socket_type=bpy.types.NodeSocketMatrix)


def transformed(
    value: Term,
    source: Expr,
    /,
    *,
    kind: type[bpy.types.FunctionNodeTransformPoint | bpy.types.FunctionNodeTransformDirection | bpy.types.FunctionNodeProjectPoint] = bpy.types.FunctionNodeTransformPoint,
) -> Expr:
    """Applies a matrix to a point, a direction without translation, or a point with perspective division."""
    return Expr.of(kind, value, source, socket_type=bpy.types.NodeSocketVector)


def transform(*, translation: Term | None = None, rotation: Term | None = None, scale: Term | None = None) -> Expr:
    """Builds a 4x4 transform matrix via `FunctionNodeCombineTransform`."""
    entries = tuple((name, value) for name, value in (("Translation", translation), ("Rotation", rotation), ("Scale", scale)) if value is not None)
    return Expr(kind=bpy.types.FunctionNodeCombineTransform, inputs=entries, socket="Transform", socket_type=bpy.types.NodeSocketMatrix)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["cell", "composed", "inverted", "matrix", "transform", "transformed"]
