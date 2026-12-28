"""Matrix and transform nodes."""

from collections.abc import Mapping
from functools import reduce

import bpy

from rasm.nodes.expressions.values import Expr, Input

# --- [OPERATIONS] -----------------------------------------------------------------------


def combine_matrix(cells: Mapping[tuple[int, int], Input[float]], /) -> Expr:
    """Builds Combine Matrix of cells keyed by 1-based `(row, column)`, identity elsewhere."""
    return Expr(
        kind=bpy.types.FunctionNodeCombineMatrix, inputs=tuple((f"Column {column} Row {row}", value) for (row, column), value in cells.items()), socket="Matrix", socket_type=bpy.types.NodeSocketMatrix
    )


def separate_matrix(source: Expr, row: int, column: int, /) -> Expr:
    """Reads one matrix entry by 1-based `(row, column)`."""
    return Expr.of(bpy.types.FunctionNodeSeparateMatrix, source, socket=f"Column {column} Row {row}")


def multiply_matrices(first: Expr, /, *others: Expr) -> Expr:
    """Matrix product of matrix terms, the last applied first."""
    return reduce(lambda held, other: Expr.of(bpy.types.FunctionNodeMatrixMultiply, held, other, socket_type=bpy.types.NodeSocketMatrix), others, first)


def invert_matrix(source: Expr, /) -> Expr:
    """Inverse of a matrix term, its `Invertible` output beside."""
    return Expr.of(bpy.types.FunctionNodeInvertMatrix, source, socket="Matrix", socket_type=bpy.types.NodeSocketMatrix)


def transform_point(value: Input, matrix: Expr, /) -> Expr:
    """Applies a matrix to a point."""
    return Expr.of(bpy.types.FunctionNodeTransformPoint, value, matrix, socket_type=bpy.types.NodeSocketVector)


def transform_direction(value: Input, matrix: Expr, /) -> Expr:
    """Applies a matrix to a direction, leaving its translation out."""
    return Expr.of(bpy.types.FunctionNodeTransformDirection, value, matrix, socket_type=bpy.types.NodeSocketVector)


def project_point(value: Input, matrix: Expr, /) -> Expr:
    """Applies a matrix to a point and divides by its perspective."""
    return Expr.of(bpy.types.FunctionNodeProjectPoint, value, matrix, socket_type=bpy.types.NodeSocketVector)


def combine_transform(*, translation: Input | None = None, rotation: Input | None = None, scale: Input | None = None) -> Expr:
    """Builds a 4x4 transform matrix via `FunctionNodeCombineTransform`."""
    entries = tuple((name, value) for name, value in (("Translation", translation), ("Rotation", rotation), ("Scale", scale)) if value is not None)
    return Expr(kind=bpy.types.FunctionNodeCombineTransform, inputs=entries, socket="Transform", socket_type=bpy.types.NodeSocketMatrix)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["combine_matrix", "combine_transform", "invert_matrix", "multiply_matrices", "project_point", "separate_matrix", "transform_direction", "transform_point"]
