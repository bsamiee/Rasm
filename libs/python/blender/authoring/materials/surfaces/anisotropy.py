"""GGX lobe orientation, slope variance and tangent frames."""

from collections.abc import Mapping
from math import tau
from typing import Self

import bpy
import msgspec

from rasm.materials.surfaces.closures import Bsdf, bsdf_inputs, bsdf_socket, input_value, socket_name
from rasm.materials.surfaces.inputs import product, unit_factor, value_or
from rasm.materials.surfaces.normals import tangent_normal, uv_frame
from rasm.nodes.expressions.terms import Expr, math, mixed, Scalar, Term, vector, xyz

# --- [TYPES] ----------------------------------------------------------------------------


class Orientation(msgspec.Struct, frozen=True):
    """Signed GGX stretch with double-angle UV moments or an explicit world tangent."""

    cosine: Scalar
    sine: Scalar
    stretch: Scalar = 1.0
    rotation_turns: Scalar = 0.0
    tangent: Term = None

    @classmethod
    def from_tangent(cls, tangent: Term, stretch: Scalar, /, *, rotation_turns: Scalar = 0.0) -> Self:
        """Sets the primary axis in world space, with negative stretch swapping the two widths."""
        return cls(1.0, 0.0, stretch, rotation_turns, tangent)


# --- [OPERATIONS] -----------------------------------------------------------------------


def aspect_fit(energy: Term, ratio: Term, /) -> tuple[Expr, Expr]:
    """Fit roughness and anisotropy to the energy and aspect ratio of a GGX lobe."""
    aspect = math("MAXIMUM", 0.1, ratio)
    return (math("MULTIPLY", energy, (2.0 * aspect) / (1.0 + aspect**2.0)) ** 0.25, (1.0 - aspect) / 0.9)


def lobe_inputs(
    names: Mapping[str, str], kind: Bsdf, native: Mapping[str, Term], uv_map: str, orientation: Orientation | None, variance: Scalar | None, normal: Term, prefix: str, /
) -> dict[str, Term]:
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
            magnitude = math("ABSOLUTE", x) if y == 0.0 else vector("LENGTH", xyz(x, y))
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


def _project(axis: Term, normal: Term, /) -> Expr:
    return vector("NORMALIZE", vector("CROSS_PRODUCT", normal, vector("CROSS_PRODUCT", axis, normal)))


def _oriented_axis(uv_map: str, tangent: Term, angle: Expr, geometry: Expr, /) -> Expr:
    axis = mixed(abs(geometry["Z"]) < 0.9, (1.0, 0.0, 0.0), (0.0, 0.0, 1.0))
    base = _project(value_or(tangent, axis), geometry)
    rotated = Expr(
        kind=bpy.types.ShaderNodeVectorRotate,
        inputs=(("Vector", base), ("Axis", geometry), ("Angle", angle)),
        socket="Vector",
        socket_type=bpy.types.NodeSocketVector,
        members={"rotation_type": "AXIS_ANGLE"},
    )
    if tangent is not None:
        return rotated

    chart = tangent_normal(xyz(math("COSINE", angle), math("SINE", angle)), uv_map=uv_map, base="DISPLACED", signed=True)
    _, chart_tangent = uv_frame(uv_map)
    return mixed(vector("LENGTH", chart_tangent) > 0.0, rotated, chart)


def geometry_normal() -> Expr:
    """Read the shading normal from the geometry node."""
    return Expr.of(bpy.types.ShaderNodeNewGeometry, socket="Normal", socket_type=bpy.types.NodeSocketVector)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Orientation", "geometry_normal"]
