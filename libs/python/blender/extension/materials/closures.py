"""Native shader closures, optical relief, and editable material trees."""

from collections.abc import Iterable, Mapping
from contextlib import ExitStack
from functools import cache
from types import MappingProxyType
from typing import Annotated, Final, Literal

import bpy
from expression import NOTHING, Ok, Option, option, Some
import msgspec

from rasm.records.faults import joined, Outcome

from ..data.ids.ownership import retained
from ..data.lifecycle.identity import Identity
from ..data.rna.descriptors import Descriptor, Value
from ..nodes.expressions import lowered
from ..nodes.graph import OUTPUTS
from ..nodes.groups import grouped
from ..nodes.reconcile import reconciled
from ..nodes.stock import resolve_stocks, StockInput
from ..nodes.terms import Expr, math, Scalar, Term, typed_mix, vector, xyz
from ..nodes.trees import tree_of

type ColorExpr = Annotated[Expr, bpy.types.NodeSocketColor]
type VectorExpr = Annotated[Expr, bpy.types.NodeSocketVector]
type Bsdf = type[bpy.types.ShaderNodeBsdfPrincipled | bpy.types.ShaderNodeBsdfOpenPBR]

DISPLACEMENT_METHOD: Final = Descriptor.of(bpy.types.Material, ("displacement_method",), bpy.types.EnumProperty)
FILM_THICKNESS: Final = "Thin Film Thickness"
FILM_WEIGHT: Final = "Thin Film Weight"
PRINCIPLED_INPUTS: Final[Mapping[str, str | None]] = MappingProxyType({
    "Base Weight": None,
    "Base Metalness": "Metallic",
    "Base Diffuse Roughness": "Diffuse Roughness",
    "Specular Weight": "Specular IOR Level",
    "Specular Color": "Specular Tint",
    "Specular Roughness": "Roughness",
    "Specular Roughness Anisotropy": "Anisotropic",
    "Specular IOR": "IOR",
    "Transmission Color": None,
    "Transmission Depth": None,
    "Transmission Scatter": None,
    "Transmission Scatter Anisotropy": None,
    "Subsurface Color": None,
    "Subsurface Radius": "Subsurface Scale",
    "Subsurface Radius Scale": "Subsurface Radius",
    "Subsurface Scatter Anisotropy": "Subsurface Anisotropy",
    "Coat Color": "Coat Tint",
    "Coat Roughness Anisotropy": None,
    "Coat Darkening": None,
    "Fuzz Weight": "Sheen Weight",
    "Fuzz Color": "Sheen Tint",
    "Fuzz Roughness": "Sheen Roughness",
    "Emission Luminance": "Emission Strength",
    "Geometry Opacity": "Alpha",
    "Geometry Thin Walled": "Thin Wall",
    "Geometry Normal": "Normal",
    "Geometry Tangent": "Tangent",
    "Geometry Coat Normal": "Coat Normal",
    "Geometry Coat Tangent": None,
})


class ThinFilm(msgspec.Struct, frozen=True):
    """An optical film in micrometers with its own index of refraction and area weight."""

    thickness_um: Scalar
    ior: Scalar | None = None
    weight: Scalar | None = None

    def inputs(self, kind: Bsdf, /) -> dict[str, Term]:
        """Projects micrometers to the native closure's film thickness units."""
        thickness = self.thickness_um if kind is bpy.types.ShaderNodeBsdfOpenPBR else product(self.thickness_um, 1000.0)
        return ports(((FILM_THICKNESS, thickness), ("Thin Film IOR", self.ior), (FILM_WEIGHT, 1.0 if self.weight is None else self.weight)))


def ports(terms: Iterable[tuple[str | None, Term]], /) -> dict[str, Term]:
    return {name: term for name, term in terms if name is not None and term is not None}


def bsdf_socket(kind: Bsdf, openpbr_name: str, /) -> str | None:
    """Returns the native input name for an OpenPBR input role, when supported."""
    return PRINCIPLED_INPUTS.get(openpbr_name, openpbr_name) if kind is bpy.types.ShaderNodeBsdfPrincipled else openpbr_name


def bsdf_inputs(kind: Bsdf, roles: Iterable[tuple[str | None, Term]], /) -> dict[str, Term]:
    """Projects shared roles and units using the destination closure's native inputs."""
    supplied = ports(roles)
    native = {socket: term for role, term in supplied.items() if (socket := bsdf_socket(kind, role)) is not None}
    if kind is bpy.types.ShaderNodeBsdfOpenPBR:
        return native

    base_color = option.of_optional(supplied.get("Base Color"))
    mapped_weight = option.of_optional(supplied.get("Specular Weight")).map(lambda weight: product(weight, 0.5))
    thickness = option.of_optional(supplied.get(FILM_THICKNESS)).map(lambda value: product(value, 1000.0))
    weighted_color = option.of_optional(supplied.get("Base Weight")).map(
        lambda weight: typed_mix(bpy.types.NodeSocketColor, 1.0, base_color.default_with(lambda: stock_default(kind, "Base Color")), weight, blend="MULTIPLY")
    )
    return native | ports((("Base Color", weighted_color.to_optional()), ("Specular IOR Level", mapped_weight.to_optional()), (FILM_THICKNESS, thickness.to_optional())))


@cache
def stock_default(kind: Bsdf, name: str, /) -> Value:
    stock = StockInput(node=kind, input=name)
    match resolve_stocks((stock,)):
        case Ok(specs):
            return specs[stock].default_value
        case issue:
            raise LookupError(stock, issue)


def mix_shader(factor: Term, uncovered: Expr, covered: Expr, /) -> Expr:
    """Mixes two complete surface closures by lateral area fraction."""
    return (
        (uncovered, covered)[int(factor >= 1.0)]
        if isinstance(factor, int | float) and (factor <= 0.0 or factor >= 1.0)
        else Expr.of(bpy.types.ShaderNodeMixShader, factor, uncovered, covered, socket_type=bpy.types.NodeSocketShader)
    )


def product(first: Term, second: Term, /) -> Term:
    return first * second if isinstance(first, int | float) and isinstance(second, int | float) else math("MULTIPLY", first, second)


def unit_factor(value: Term, /) -> Expr | float:
    return min(1.0, max(0.0, value)) if isinstance(value, int | float) else math("MULTIPLY", value, 1.0, clamp=True)


def bsdf(inputs: Mapping[str, Term], /, *, kind: Bsdf = bpy.types.ShaderNodeBsdfPrincipled, coverage: Term | None = None, film: ThinFilm | None = None) -> Expr:
    """Builds a BSDF from native socket terms, physical cutout, and optical film."""
    terms = (film.inputs(kind) if film is not None else {}) | ports(inputs.items())
    alpha = bsdf_socket(kind, "Geometry Opacity") or "Geometry Opacity"
    supplied = terms | ({} if coverage is None else {alpha: product(unit_factor(terms.get(alpha, 1.0)), unit_factor(coverage))})
    thickness, weight = (supplied.get(name) for name in (FILM_THICKNESS, FILM_WEIGHT))

    def shader(native: Mapping[str, Term], /) -> Expr:
        return Expr(kind=kind, inputs=tuple(native.items()), socket="BSDF", socket_type=bpy.types.NodeSocketShader)

    principal = kind is bpy.types.ShaderNodeBsdfPrincipled
    native = {name: value for name, value in supplied.items() if not principal or name != FILM_WEIGHT}
    return (
        mix_shader(weight, shader(native | {FILM_THICKNESS: 0.0}), shader(native))
        if principal and thickness is not None and thickness != 0.0 and weight is not None and weight != 1.0
        else shader(native)
    )


def bump(height: Term, /, *, distance: Term = None, strength: Term = None, normal: Term = None, filter_width: Term = None) -> Expr:
    """Perturbs a shading normal at the given scene-unit distance and pixel filter width."""
    inputs = (("Height", height), ("Distance", distance), ("Strength", strength), ("Normal", normal), ("Filter Width", filter_width))
    return Expr(kind=bpy.types.ShaderNodeBump, inputs=tuple(ports(inputs).items()), socket=0, socket_type=bpy.types.NodeSocketVector)


def displacement(height: Term, /, *, scale: Term, midlevel: Term = 0.0, space: Literal["OBJECT", "WORLD"] = "OBJECT") -> Expr:
    """Converts signed height to native displacement in object or world units."""
    return Expr.of(bpy.types.ShaderNodeDisplacement, height, midlevel, scale, socket_type=bpy.types.NodeSocketVector, members={"space": space})


def tangent_normal(
    color: Term, /, *, uv_map: str = "", strength: Term = 1.0, convention: Literal["OPENGL", "DIRECTX"] = "OPENGL", base: Literal["ORIGINAL", "DISPLACED"] | None = None, signed: bool = False
) -> Expr:
    """Decodes a tangent normal in the named UV frame using Blender's handedness and base surface."""
    encoded = vector("MULTIPLY_ADD", color, (0.5, 0.5, 0.5), (0.5, 0.5, 0.5)) if signed else color
    return Expr.of(
        bpy.types.ShaderNodeNormalMap, strength, encoded, socket_type=bpy.types.NodeSocketVector, members={"uv_map": uv_map, "convention": convention, **({"base": base} if base is not None else {})}
    )


def shading_vector(value: Term, /, *, vector_type: Literal["VECTOR", "NORMAL"], to: Literal["OBJECT", "WORLD"]) -> Expr:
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


def surface(
    held: bpy.types.Material,
    shader: Term,
    identity: Identity,
    /,
    *,
    displacement: Term | None = None,
    volume: Term = None,
    thickness: Term = None,
    targets: Mapping[Literal["EEVEE", "CYCLES"], Mapping[Literal["Surface", "Volume", "Displacement", "Thickness"], Term]] = MappingProxyType({}),
    method: Literal["BUMP", "DISPLACEMENT", "BOTH"] | None = None,
    aovs: Iterable[Expr] = (),
    scope: Option[ExitStack] = NOTHING,
) -> Outcome[bpy.types.Material]:
    """Installs the default terminal and optional renderer-specific surface, volume and displacement."""
    shared: dict[str, Term] = {"Surface": shader, "Volume": volume, "Displacement": displacement, "Thickness": thickness}
    outputs = tuple(
        Expr(
            kind=bpy.types.ShaderNodeOutputMaterial,
            inputs=tuple(ports((shared | dict(override)).items()).items()),
            members={"target": target, "is_active_output": True},
            key=Some(OUTPUTS if target == "ALL" else f"{OUTPUTS}_{target.lower()}"),
        )
        for target, override in (("ALL", {}), *targets.items())
    )
    displaced = displacement is not None or any(inputs.get("Displacement") is not None for inputs in targets.values())
    mode = method or ("BOTH" if displaced else DISPLACEMENT_METHOD.prop.default)
    with ExitStack() as rollback:
        return retained(
            joined(lambda graph, tree: reconciled(graph, tree, identity, scope=Some(rollback)), lowered(bpy.types.ShaderNodeTree, *outputs, *aovs), tree_of(held))
            .bind(lambda _: DISPLACEMENT_METHOD.write(held, mode))
            .map(lambda prior: prior.map(lambda value: rollback.callback(DISPLACEMENT_METHOD.write, held, value)))
            .map(lambda _: held),
            rollback,
            scope,
        )


@grouped(kind=bpy.types.ShaderNodeTree)
def color_matrix(color: ColorExpr, red: VectorExpr, green: VectorExpr, blue: VectorExpr, gain: Expr) -> ColorExpr:
    """Shared shader group multiplying color by matrix rows and gain."""
    return vector("SCALE", xyz(*(vector("DOT_PRODUCT", color, row) for row in (red, green, blue))), gain)


__all__ = ["Bsdf", "ThinFilm", "bsdf", "bsdf_inputs", "bsdf_socket", "bump", "color_matrix", "displacement", "mix_shader", "shading_vector", "surface", "tangent_normal", "uv_frame"]
