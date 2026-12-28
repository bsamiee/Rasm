"""Bump, displacement and tangent frames in shader graphs, and the stretch of a GGX lobe along them."""

from collections.abc import Mapping
from math import tau
from typing import Literal, Self

import bpy
import msgspec

from rasm.materials.surfaces.closures import Bsdf, bsdf_inputs, bsdf_socket, input_value, ports, socket_name
from rasm.materials.surfaces.inputs import product, unit_factor, value_or
from rasm.nodes.expressions.values import combine_xyz, Expr, Input, math, mix, vector_math, vector_rotate

# --- [TYPES] ----------------------------------------------------------------------------


class Orientation(msgspec.Struct, frozen=True):
    """Signed GGX stretch with double-angle UV moments or an explicit world tangent."""

    cosine: Input[float]
    sine: Input[float]
    stretch: Input[float] = 1.0
    rotation_turns: Input[float] = 0.0
    tangent: Input = None

    @classmethod
    def from_tangent(cls, tangent: Input, stretch: Input[float], /, *, rotation_turns: Input[float] = 0.0) -> Self:
        """Sets the primary axis in world space, with negative stretch swapping the two widths."""
        return cls(1.0, 0.0, stretch, rotation_turns, tangent)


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


# --- [LOBES]


def aspect_fit(energy: Input, ratio: Input, /) -> tuple[Expr, Expr]:
    """Fit roughness and anisotropy to the energy and aspect ratio of a GGX lobe."""
    aspect = math("MAXIMUM", 0.1, ratio)
    return (math("MULTIPLY", energy, (2.0 * aspect) / (1.0 + aspect**2.0)) ** 0.25, (1.0 - aspect) / 0.9)


def lobe_inputs(
    names: Mapping[str, str], kind: Bsdf, native: Mapping[str, Input], uv_map: str, orientation: Orientation | None, variance: Input[float] | None, normal: Input, prefix: str, /
) -> dict[str, Input]:
    """Project the tangent onto the surface and broaden the lobe by its slope variance."""
    rough, anisotropy, tangent = (names[prefix + name] for name in ("roughness", "anisotropy", "tangent"))
    socket = socket_name(kind, rough)
    authored = native.get(socket)
    if (orientation is None or orientation.stretch == 0.0) and variance in {None, 0.0}:
        return {} if authored is None else {socket: unit_factor(authored)}

    moment = math("POWER", unit_factor(input_value(kind, rough, native)), 4.0)
    broadening = math("MAXIMUM", 0.0, variance) if variance not in {None, 0.0} else 0.0
    tangent_socket = bsdf_socket(kind, tangent)
    principled = kind is bpy.types.ShaderNodeBsdfPrincipled
    geometry = geometry_normal()
    match orientation:
        case None:
            axis = native.get(tangent_socket) if tangent_socket is not None else None
            amount = native.get(socket_name(kind, anisotropy))
            if axis is None or amount in {None, 0.0}:
                return {socket: math("ADD", moment, broadening, clamp=True) ** 0.25}
            ratio = math("SUBTRACT", 1.0, product(unit_factor(amount), 0.9 if principled else 1.0))
            major = moment / ratio if principled else 2.0 * moment / (1.0 + ratio**2.0)
            minor = major * ratio**2.0
        case Orientation(cosine=cosine, sine=sine, stretch=stretch, tangent=axis, rotation_turns=turns):
            x = stretch if cosine == 1.0 else math("MULTIPLY", cosine, stretch)
            y = 0.0 if sine == 0.0 else math("MULTIPLY", sine, stretch)
            magnitude = math("ABSOLUTE", x) if y == 0.0 else vector_math("LENGTH", combine_xyz(x, y))
            aspect = 1.0 - unit_factor(magnitude)
            major, minor = moment / math("MAXIMUM", moment, aspect), moment * aspect
            angle = math("MULTIPLY_ADD", turns, tau, 0.5 * math("ARCTAN2", y, x))
            axis = _oriented_axis(uv_map, axis, angle, geometry) if tangent_socket is not None else None

    wide, narrow = (math("ADD", width, broadening, clamp=True) for width in (major, minor))
    energy = 0.5 * (wide + narrow)
    if axis is None:
        return {socket: energy**0.25}
    ratio = math("SQRT", narrow / wide)
    fitted, amount = aspect_fit(energy, ratio) if principled else (energy**0.25, 1.0 - ratio)
    return bsdf_inputs(kind, ((rough, fitted), (anisotropy, amount), (tangent, _project(axis, value_or(normal, geometry)))))


def _project(axis: Input, normal: Input, /) -> Expr:
    return vector_math("NORMALIZE", vector_math("CROSS_PRODUCT", normal, vector_math("CROSS_PRODUCT", axis, normal)))


def _oriented_axis(uv_map: str, tangent: Input, angle: Expr, geometry: Expr, /) -> Expr:
    axis = mix(abs(geometry["Z"]) < 0.9, (1.0, 0.0, 0.0), (0.0, 0.0, 1.0))
    base = _project(value_or(tangent, axis), geometry)
    turned = vector_rotate(base, angle, geometry)
    if tangent is not None:
        return turned

    chart = tangent_normal(combine_xyz(math("COSINE", angle), math("SINE", angle)), uv_map=uv_map, base="DISPLACED", signed=True)
    _, chart_tangent = uv_frame(uv_map)
    return mix(vector_math("LENGTH", chart_tangent) > 0.0, turned, chart)


def geometry_normal() -> Expr:
    """Read the shading normal from the geometry node."""
    return Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Normal", socket_type=bpy.types.NodeSocketVector)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Orientation"]
