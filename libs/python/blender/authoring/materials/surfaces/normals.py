"""Bump, displacement and normal coordinates in shader graphs."""

from typing import Literal

import bpy
from rasm.nodes.expressions.values import Expr, Input, vector_math

from rasm.materials.surfaces.closures import ports

# --- [OPERATIONS] -----------------------------------------------------------------------


def bump(height: Input, /, *, distance: Input = None, strength: Input = None, normal: Input = None, filter_width: Input = None, invert: bool = False) -> Expr:
    """Perturbs a normal using a scene-unit distance and a constant pixel filter width."""
    inputs = (("Height", height), ("Distance", distance), ("Strength", strength), ("Normal", normal), ("Filter Width", filter_width))
    return Expr(kind=bpy.types.ShaderNodeBump, inputs=tuple(ports(inputs).items()), members={"invert": invert}, socket=0, socket_type=bpy.types.NodeSocketVector)


def displacement(height: Input, /, *, scale: Input, midlevel: Input = 0.0, space: Literal["OBJECT", "WORLD"] = "OBJECT") -> Expr:
    """Converts signed height to native displacement in object or world units."""
    return Expr.of(bpy.types.ShaderNodeDisplacement, height, midlevel, scale, socket_type=bpy.types.NodeSocketVector, members={"space": space})


def tangent_normal(
    color: Input, /, *, uv_map: str = "", strength: Input = 1.0, convention: Literal["OPENGL", "DIRECTX"] = "OPENGL", base: Literal["ORIGINAL", "DISPLACED"] | None = None, signed: bool = False
) -> Expr:
    """Decodes a tangent normal in the named UV frame using Blender's handedness and base install_surface."""
    encoded = vector_math("MULTIPLY_ADD", color, (0.5, 0.5, 0.5), (0.5, 0.5, 0.5)) if signed else color
    return Expr.of(
        bpy.types.ShaderNodeNormalMap, strength, encoded, socket_type=bpy.types.NodeSocketVector, members={"uv_map": uv_map, "convention": convention, **({"base": base} if base is not None else {})}
    )


def shading_vector(value: Input, /, *, vector_type: Literal["VECTOR", "NORMAL"], to: Literal["OBJECT", "WORLD"]) -> Expr:
    """Transforms a shading direction or normal between world and object space."""
    return Expr.of(
        bpy.types.ShaderNodeVectorTransform,
        value,
        socket_type=bpy.types.NodeSocketVector,
        members={"vector_type": vector_type, "convert_from": "WORLD" if to == "OBJECT" else "OBJECT", "convert_to": to},
    )


def uv_frame(name: str, /) -> tuple[Expr, Expr]:
    """Returns texture coordinates and shading tangent from the same named UV chart."""
    return (
        Expr.of(bpy.types.ShaderNodeUVMap, socket_type=bpy.types.NodeSocketVector, members={"uv_map": name}),
        Expr.of(bpy.types.ShaderNodeTangent, socket_type=bpy.types.NodeSocketVector, members={"uv_map": name, "direction_type": "UV_MAP"}),
    )


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["bump", "displacement", "shading_vector", "tangent_normal", "uv_frame"]
