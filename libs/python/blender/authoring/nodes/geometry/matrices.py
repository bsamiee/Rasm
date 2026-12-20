"""Matrix and transform expressions."""

from collections.abc import Mapping

import bpy

from rasm.nodes.expressions.terms import Expr, Scalar, Term

# --- [OPERATIONS] ---------------------------------------------------------------------------


def matrix(cells: Mapping[tuple[int, int], Scalar], /) -> Expr:
    """Builds Combine Matrix of cells keyed by 1-based `(row, column)`, namespace elsewhere."""
    return Expr(
        kind=bpy.types.FunctionNodeCombineMatrix, inputs=tuple((f"Column {column} Row {row}", value) for (row, column), value in cells.items()), socket="Matrix", socket_type=bpy.types.NodeSocketMatrix
    )


def cell(source: Expr, row: int, column: int, /) -> Expr:
    """Reads one matrix entry by 1-based `(row, column)`."""
    return Expr(kind=bpy.types.FunctionNodeSeparateMatrix, inputs=(("Matrix", source),), socket=f"Column {column} Row {row}")


def composed(first: Expr, second: Expr, /) -> Expr:
    """Matrix product of two matrix terms, `second` applied first."""
    return Expr(kind=bpy.types.FunctionNodeMatrixMultiply, inputs=(("Matrix", first), ("Matrix_001", second)), socket="Matrix", socket_type=bpy.types.NodeSocketMatrix)


def inverted(source: Expr, /) -> Expr:
    """Inverse of a matrix term, its `Invertible` output beside."""
    return Expr(kind=bpy.types.FunctionNodeInvertMatrix, inputs=(("Matrix", source),), socket="Matrix", socket_type=bpy.types.NodeSocketMatrix)


def transformed(
    value: Term,
    source: Expr,
    /,
    *,
    kind: type[bpy.types.FunctionNodeTransformPoint | bpy.types.FunctionNodeTransformDirection | bpy.types.FunctionNodeProjectPoint] = bpy.types.FunctionNodeTransformPoint,
) -> Expr:
    """Applies a matrix to a point, a direction without translation, or a point with perspective division."""
    socket = "Direction" if kind is bpy.types.FunctionNodeTransformDirection else "Vector"
    return Expr(kind=kind, inputs=((socket, value), ("Transform", source)), socket=socket, socket_type=bpy.types.NodeSocketVector)


def transform(*, translation: Term | None = None, rotation: Term | None = None, scale: Term | None = None) -> Expr:
    """Builds a 4x4 transform matrix via `FunctionNodeCombineTransform`."""
    entries = tuple((name, value) for name, value in (("Translation", translation), ("Rotation", rotation), ("Scale", scale)) if value is not None)
    return Expr(kind=bpy.types.FunctionNodeCombineTransform, inputs=entries, socket="Transform", socket_type=bpy.types.NodeSocketMatrix)


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["cell", "composed", "inverted", "matrix", "transform", "transformed"]
