"""Native shader closures, optical relief, and editable material trees."""

from collections.abc import Iterable, Mapping
from contextlib import ExitStack
from functools import cache
from types import MappingProxyType
from typing import Annotated, Final, Literal, Self

import bpy
from expression import NOTHING, Ok, Option, option, Some
import msgspec

from rasm.blender.data.ids.ownership import retained
from rasm.blender.data.lifecycle.identity import Identity
from rasm.blender.data.rna.descriptors import Descriptor, Value
from rasm.blender.nodes.expressions import lowered
from rasm.blender.nodes.graph import OUTPUTS
from rasm.blender.nodes.groups import grouped
from rasm.blender.nodes.reconcile import reconciled
from rasm.blender.nodes.stock import resolve_stocks, StockInput
from rasm.blender.nodes.terms import Expr, math, Term, typed_mix, vector, xyz
from rasm.blender.nodes.trees import tree_of
from rasm.records.faults import joined, Outcome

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

    thickness_um: Term
    ior: Term = None
    weight: Term = None

    def inputs(self, kind: Bsdf, /) -> dict[str, Term]:
        """Projects micrometers to the native closure's film thickness units."""
        return bsdf_inputs(kind, ((FILM_THICKNESS, self.thickness_um), ("Thin Film IOR", self.ior), (FILM_WEIGHT, 1.0 if self.weight is None else self.weight)))

    @classmethod
    def from_inputs(cls, kind: Bsdf, native: Mapping[str, Term], /) -> Self | None:
        """Resolves authored film inputs from a native closure in micrometers."""
        thickness, weight = native.get(FILM_THICKNESS), native.get(FILM_WEIGHT)
        if thickness is None and weight is None:
            return None
        width = option.of_optional(thickness).default_with(lambda: stock_default(kind, FILM_THICKNESS))
        ior = option.of_optional(native.get("Thin Film IOR")).default_with(lambda: stock_default(kind, "Thin Film IOR"))
        if kind is bpy.types.ShaderNodeBsdfOpenPBR:
            return cls(width, ior, unit_factor(weight) if weight is not None else stock_default(kind, FILM_WEIGHT))
        return cls(product(width, 0.001), ior, unit_factor(weight) if weight is not None else 1.0)


def ports(terms: Iterable[tuple[str | None, Term]], /) -> dict[str, Term]:
    """Collects supplied terms for available native sockets."""
    return {name: term for name, term in terms if name is not None and term is not None}


def bsdf_socket(kind: Bsdf, openpbr_name: str, /) -> str | None:
    """Returns the native input name for an OpenPBR input role, when supported."""
    return PRINCIPLED_INPUTS.get(openpbr_name, openpbr_name) if kind is bpy.types.ShaderNodeBsdfPrincipled else openpbr_name


def bsdf_inputs(kind: Bsdf, roles: Iterable[tuple[str | None, Term]], /) -> dict[str, Term]:
    """Projects shared roles and units using the destination closure's native inputs."""
    supplied = ports(roles)
    if kind is bpy.types.ShaderNodeBsdfOpenPBR:
        return supplied
    if (weight := supplied.get("Base Weight")) is not None:
        color = option.of_optional(supplied.get("Base Color")).default_with(lambda: stock_default(kind, "Base Color"))
        supplied = supplied | {"Base Color": typed_mix(bpy.types.NodeSocketColor, 1.0, color, weight, blend="MULTIPLY")}
    scale = {FILM_THICKNESS: 1000.0, "Specular Weight": 0.5}
    return ports((bsdf_socket(kind, role), product(term, scale.get(role, 1.0))) for role, term in supplied.items())


@cache
def stock_default(kind: Bsdf, name: str, /) -> Value:
    """Reads the default of a native shader input."""
    stock = StockInput(node=kind, input=name)
    match resolve_stocks((stock,)):
        case Ok(specs):
            return specs[stock].default_value
        case issue:
            raise LookupError(stock, issue)


def mix_shader(factor: Term, uncovered: Expr, covered: Expr, /) -> Expr:
    """Mixes two complete surface closures by lateral area fraction."""
    match factor:
        case int() | float() if factor <= 0.0:
            return uncovered
        case int() | float() if factor >= 1.0:
            return covered
        case _:
            return Expr.of(bpy.types.ShaderNodeMixShader, factor, uncovered, covered, socket_type=bpy.types.NodeSocketShader)


def product(first: Term, second: Term, /) -> Term:
    """Multiplies scalar terms and folds literal identities."""
    match first, second:
        case (0.0, _) | (_, 0.0 | None):
            return 0.0
        case 1.0, _:
            return second
        case _, 1.0:
            return first
        case ((int() | float()), (int() | float())):
            return first * second
        case _:
            return math("MULTIPLY", first, second)


def unit_factor(value: Term, /) -> Expr | float:
    """Restricts a factor to its physical interval."""
    return min(1.0, max(0.0, value)) if isinstance(value, int | float) else math("MULTIPLY", value, 1.0, clamp=True)


def _shader(kind: Bsdf | type[bpy.types.ShaderNodeBsdfMetallic], native: Mapping[str, Term], /, **members: Value) -> Expr:
    return Expr(kind=kind, inputs=tuple(native.items()), members=members, socket="BSDF", socket_type=bpy.types.NodeSocketShader)


def _film_area(kind: Bsdf | type[bpy.types.ShaderNodeBsdfMetallic], supplied: dict[str, Term], /, **members: Value) -> Expr:
    native = {name: term for name, term in supplied.items() if name != FILM_WEIGHT}
    bare = native | {FILM_THICKNESS: 0.0}
    weight = unit_factor(supplied.get(FILM_WEIGHT, 1.0))
    match weight, native.get(FILM_THICKNESS):
        case (0.0, _) | (_, 0.0):
            return _shader(kind, bare, **members)
        case 1.0, _:
            return _shader(kind, native, **members)
        case _:
            return mix_shader(weight, _shader(kind, bare, **members), _shader(kind, native, **members))


def bsdf(inputs: Mapping[str, Term], /, *, kind: Bsdf = bpy.types.ShaderNodeBsdfPrincipled, coverage: Term | None = None, film: ThinFilm | None = None) -> Expr:
    """Builds a BSDF from native socket terms, physical cutout, and optical film."""
    terms = (film.inputs(kind) if film is not None else {}) | ports(inputs.items())
    alpha = bsdf_socket(kind, "Geometry Opacity") or "Geometry Opacity"
    supplied = terms | ({} if coverage is None else {alpha: product(unit_factor(terms.get(alpha, 1.0)), unit_factor(coverage))})
    return _film_area(kind, supplied) if kind is bpy.types.ShaderNodeBsdfPrincipled and FILM_WEIGHT in supplied else _shader(kind, supplied)


def conductor_bsdf(
    ior: Term, extinction: Term, /, *, roughness: Term, anisotropy: Term = None, normal: Term = None, tangent: Term = None, opacity: Term = 1.0, film_nm: tuple[Term, Term, Term] = (None, None, None)
) -> Expr:
    """Builds multiscatter GGX with complex RGB IOR and a separately weighted optical film."""
    thickness, film_ior, film_weight = film_nm
    native = ports((
        ("IOR", ior),
        ("Extinction", extinction),
        ("Roughness", roughness),
        ("Anisotropy", anisotropy),
        ("Normal", normal),
        ("Tangent", tangent),
        (FILM_THICKNESS, thickness),
        ("Thin Film IOR", film_ior),
        (FILM_WEIGHT, film_weight),
    ))
    kind = bpy.types.ShaderNodeBsdfMetallic
    shader = _film_area(kind, native, fresnel_type="PHYSICAL_CONDUCTOR")
    return shader if opacity == 1.0 else mix_shader(opacity, Expr.of(bpy.types.ShaderNodeBsdfTransparent, socket_type=bpy.types.NodeSocketShader), shader)


def bump(height: Term, /, *, distance: Term = None, strength: Term = None, normal: Term = None, filter_width: Term = None, invert: bool = False) -> Expr:
    """Perturbs a normal using a scene-unit distance and a constant pixel filter width."""
    inputs = (("Height", height), ("Distance", distance), ("Strength", strength), ("Normal", normal), ("Filter Width", filter_width))
    return Expr(kind=bpy.types.ShaderNodeBump, inputs=tuple(ports(inputs).items()), members={"invert": invert}, socket=0, socket_type=bpy.types.NodeSocketVector)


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
    heights = tuple(term for term in (displacement, *(inputs.get("Displacement") for inputs in targets.values())) if term is not None)
    object_maps = heights and all(isinstance(term, Expr) and term.kind is bpy.types.ShaderNodeDisplacement and term.members.get("space") == "OBJECT" for term in heights)
    mode = method or ("BOTH" if object_maps else "DISPLACEMENT" if heights else DISPLACEMENT_METHOD.prop.default)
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


__all__ = [
    "Bsdf",
    "ThinFilm",
    "bsdf",
    "bsdf_inputs",
    "bsdf_socket",
    "bump",
    "color_matrix",
    "conductor_bsdf",
    "displacement",
    "mix_shader",
    "ports",
    "product",
    "shading_vector",
    "stock_default",
    "surface",
    "tangent_normal",
    "unit_factor",
    "uv_frame",
]
