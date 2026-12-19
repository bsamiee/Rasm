"""Matrix and transform expressions."""

from collections.abc import Mapping
from typing import Literal

import bpy

from .terms import Expr, Scalar, Term

# --- [OPERATIONS] ---------------------------------------------------------------------------


def matrix(cells: Mapping[tuple[int, int], Scalar], /) -> Expr:
    """Builds Combine Matrix of cells keyed by 1-based `(row, column)`, identity elsewhere."""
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


def transpose_matrix(source: Expr, /) -> Expr:
    """Transposes a 4x4 matrix via Blender 5.4 `FunctionNodeTransposeMatrix`."""
    return Expr(kind=bpy.types.FunctionNodeTransposeMatrix, inputs=(("Matrix", source),), socket="Matrix", socket_type=bpy.types.NodeSocketMatrix)


def matrix_determinant(source: Expr, /) -> Expr:
    """Computes a 4x4 matrix determinant via Blender 5.4 `FunctionNodeMatrixDeterminant`."""
    return Expr(kind=bpy.types.FunctionNodeMatrixDeterminant, inputs=(("Matrix", source),), socket="Determinant", socket_type=bpy.types.NodeSocketFloat)


def matrix_svd(source: Expr, /, *, output: Literal["U", "S", "V"] = "S") -> Expr:
    """Computes singular value decomposition via Blender 5.4 `FunctionNodeMatrixSVD` (`U`, `S`, or `V`)."""
    socket_type = bpy.types.NodeSocketVector if output == "S" else bpy.types.NodeSocketMatrix
    return Expr(kind=bpy.types.FunctionNodeMatrixSVD, inputs=(("Matrix", source),), socket=output, socket_type=socket_type)


def transform(*, translation: Term | None = None, rotation: Term | None = None, scale: Term | None = None) -> Expr:
    """Builds a 4x4 transform matrix via Blender 5.4 `FunctionNodeCombineTransform`."""
    entries = tuple((name, value) for name, value in (("Translation", translation), ("Rotation", rotation), ("Scale", scale)) if value is not None)
    return Expr(kind=bpy.types.FunctionNodeCombineTransform, inputs=entries, socket="Transform", socket_type=bpy.types.NodeSocketMatrix)


def separate_transform(source: Expr, /, *, output: Literal["Translation", "Rotation", "Scale"] = "Translation") -> Expr:
    """Decomposes a 4x4 transform matrix via Blender 5.4 `FunctionNodeSeparateTransform`."""
    socket_type = bpy.types.NodeSocketRotation if output == "Rotation" else bpy.types.NodeSocketVector
    return Expr(kind=bpy.types.FunctionNodeSeparateTransform, inputs=(("Transform", source),), socket=output, socket_type=socket_type)


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = ["cell", "composed", "inverted", "matrix", "matrix_determinant", "matrix_svd", "separate_transform", "transform", "transformed", "transpose_matrix"]
