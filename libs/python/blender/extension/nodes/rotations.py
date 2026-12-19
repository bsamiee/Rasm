"""Rotation expressions and component conversions."""

from typing import Literal

import bpy

from .terms import Expr, Scalar, Term

# --- [TYPES] --------------------------------------------------------------------------------

type Axis = Literal["X", "Y", "Z"]


type PivotAxis = Literal["AUTO", "X", "Y", "Z"]


type RotationSpace = Literal["GLOBAL", "LOCAL"]

# --- [OPERATIONS] ---------------------------------------------------------------------------


def euler_to_rotation(euler: Term, /) -> Expr:
    """Converts Euler angles to a rotation via Blender 5.4 `FunctionNodeEulerToRotation`."""
    return Expr(kind=bpy.types.FunctionNodeEulerToRotation, inputs=(("Euler", euler),), socket="Rotation", socket_type=bpy.types.NodeSocketRotation)


def axis_angle_to_rotation(axis: Term, angle: Scalar, /) -> Expr:
    """Converts an axis and angle to a rotation via Blender 5.4 `FunctionNodeAxisAngleToRotation`."""
    return Expr(kind=bpy.types.FunctionNodeAxisAngleToRotation, inputs=(("Axis", axis), ("Angle", angle)), socket="Rotation", socket_type=bpy.types.NodeSocketRotation)


def quaternion_to_rotation(w: Scalar, x: Scalar, y: Scalar, z: Scalar, /) -> Expr:
    """Converts quaternion components `(W, X, Y, Z)` to a rotation via Blender 5.4 `FunctionNodeQuaternionToRotation`."""
    return Expr(kind=bpy.types.FunctionNodeQuaternionToRotation, inputs=(("W", w), ("X", x), ("Y", y), ("Z", z)), socket="Rotation", socket_type=bpy.types.NodeSocketRotation)


def axes_to_rotation(primary: Term, secondary: Term, /, *, primary_axis: Axis = "Z", secondary_axis: Axis = "X") -> Expr:
    """Constructs a rotation from primary and secondary basis axes via Blender 5.4 `FunctionNodeAxesToRotation`."""
    return Expr(
        kind=bpy.types.FunctionNodeAxesToRotation,
        inputs=(("Primary Axis", primary), ("Secondary Axis", secondary)),
        members={"primary_axis": primary_axis, "secondary_axis": secondary_axis},
        socket="Rotation",
        socket_type=bpy.types.NodeSocketRotation,
    )


def align_rotation_to_vector(rotation: Term, target_vector: Term, /, *, factor: Scalar = 1.0, axis: Axis = "Z", pivot_axis: PivotAxis = "AUTO") -> Expr:
    """Aligns a rotation toward a vector via Blender 5.4 `FunctionNodeAlignRotationToVector`."""
    return Expr(
        kind=bpy.types.FunctionNodeAlignRotationToVector,
        inputs=(("Rotation", rotation), ("Factor", factor), ("Vector", target_vector)),
        members={"axis": axis, "pivot_axis": pivot_axis},
        socket="Rotation",
        socket_type=bpy.types.NodeSocketRotation,
    )


def invert_rotation(rotation: Term, /) -> Expr:
    """Inverts a rotation via Blender 5.4 `FunctionNodeInvertRotation`."""
    return Expr(kind=bpy.types.FunctionNodeInvertRotation, inputs=(("Rotation", rotation),), socket="Rotation", socket_type=bpy.types.NodeSocketRotation)


def rotate_rotation(rotation: Term, rotate_by: Term, /, *, rotation_space: RotationSpace = "GLOBAL") -> Expr:
    """Composes two rotations via Blender 5.4 `FunctionNodeRotateRotation`."""
    return Expr(
        kind=bpy.types.FunctionNodeRotateRotation,
        inputs=(("Rotation", rotation), ("Rotate By", rotate_by)),
        members={"rotation_space": rotation_space},
        socket="Rotation",
        socket_type=bpy.types.NodeSocketRotation,
    )


def rotate_vector(value: Term, rotation: Term, /) -> Expr:
    """Rotates a 3D vector via Blender 5.4 `FunctionNodeRotateVector`."""
    return Expr(kind=bpy.types.FunctionNodeRotateVector, inputs=(("Vector", value), ("Rotation", rotation)), socket="Vector", socket_type=bpy.types.NodeSocketVector)


def rotation_to_euler(rotation: Term, /) -> Expr:
    """Converts a rotation to XYZ Euler angles via Blender 5.4 `FunctionNodeRotationToEuler`."""
    return Expr(kind=bpy.types.FunctionNodeRotationToEuler, inputs=(("Rotation", rotation),), socket="Euler", socket_type=bpy.types.NodeSocketVector)


def rotation_to_axis_angle(rotation: Term, /, *, output: Literal["Axis", "Angle"] = "Axis") -> Expr:
    """Converts a rotation to axis-angle via Blender 5.4 `FunctionNodeRotationToAxisAngle`."""
    socket_type = bpy.types.NodeSocketVector if output == "Axis" else bpy.types.NodeSocketFloat
    return Expr(kind=bpy.types.FunctionNodeRotationToAxisAngle, inputs=(("Rotation", rotation),), socket=output, socket_type=socket_type)


def rotation_to_quaternion(rotation: Term, /, *, output: Literal["W", "X", "Y", "Z"] = "W") -> Expr:
    """Converts a rotation to quaternion component `output` via Blender 5.4 `FunctionNodeRotationToQuaternion`."""
    return Expr(kind=bpy.types.FunctionNodeRotationToQuaternion, inputs=(("Rotation", rotation),), socket=output, socket_type=bpy.types.NodeSocketFloat)


# --- [EXPORTS] ------------------------------------------------------------------------------

__all__ = [
    "Axis",
    "PivotAxis",
    "RotationSpace",
    "align_rotation_to_vector",
    "axes_to_rotation",
    "axis_angle_to_rotation",
    "euler_to_rotation",
    "invert_rotation",
    "quaternion_to_rotation",
    "rotate_rotation",
    "rotate_vector",
    "rotation_to_axis_angle",
    "rotation_to_euler",
    "rotation_to_quaternion",
]
