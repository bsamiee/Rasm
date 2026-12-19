"""Native shader closures, optical relief, and editable material trees."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
from itertools import starmap
from types import MappingProxyType
from typing import Annotated, Final, Literal

import bpy
from expression import NOTHING, Option, Some
import msgspec

from rasm.records.faults import joined, Outcome
from rasm.records.fields import words

from ..data.ids.ownership import retained
from ..data.lifecycle.identity import Identity, Key
from ..data.rna.descriptors import Descriptor, Value
from ..nodes.expressions import lowered
from ..nodes.graph import OUTPUTS
from ..nodes.groups import built, grouped
from ..nodes.interface import Interface, Socket
from ..nodes.reconcile import NodeGroup, reconciled
from ..nodes.stock import StockInput
from ..nodes.terms import Expr, group_input, math, Scalar, Term, vector, xyz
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
    "Transmission Dispersion Scale": None,
    "Transmission Dispersion Abbe Number": None,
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
    FILM_WEIGHT: None,
    "Geometry Opacity": "Alpha",
    "Geometry Thin Walled": None,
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
        terms = ((FILM_THICKNESS, thickness), ("Thin Film IOR", self.ior), (FILM_WEIGHT, self.weight))
        return {name: term for name, term in terms if term is not None}


def bsdf_socket(kind: Bsdf, openpbr_name: str, /) -> str | None:
    """Returns the native input name for an OpenPBR input role, when supported."""
    return PRINCIPLED_INPUTS.get(openpbr_name, openpbr_name) if kind is bpy.types.ShaderNodeBsdfPrincipled else openpbr_name


def bsdf_inputs(kind: Bsdf, roles: Iterable[tuple[str | None, Term | None]], /) -> dict[str, Term]:
    """Projects authored OpenPBR roles to inputs available on a native closure."""
    return {socket: term for role, term in roles if role is not None and term is not None and (socket := bsdf_socket(kind, role)) is not None}


def mix_shader(factor: Term, uncovered: Expr, covered: Expr, /) -> Expr:
    """Mixes two complete surface closures by lateral area fraction."""
    if factor == 0.0:
        return uncovered
    if factor == 1.0:
        return covered
    return Expr.of(bpy.types.ShaderNodeMixShader, factor, uncovered, covered, socket_type=bpy.types.NodeSocketShader)


def product(first: Term, second: Term, /) -> Term:
    return first * second if isinstance(first, int | float) and isinstance(second, int | float) else math("MULTIPLY", first, second)


def bsdf(inputs: Mapping[str, Term], /, *, kind: Bsdf = bpy.types.ShaderNodeBsdfPrincipled, coverage: Term | None = None, film: ThinFilm | None = None) -> Expr:
    """Builds a BSDF from native socket terms, physical cutout, and optical film."""
    terms = (film.inputs(kind) if film is not None else {}) | dict(inputs)
    alpha = bsdf_socket(kind, "Geometry Opacity")
    masked = {alpha: product(terms[alpha], coverage) if alpha in terms else coverage} if alpha is not None and coverage is not None else {}
    supplied = terms | masked
    thickness, weight = (supplied.get(name) for name in (FILM_THICKNESS, FILM_WEIGHT))

    def shader(native: Mapping[str, Term], /) -> Expr:
        return Expr(kind=kind, inputs=tuple(native.items()), socket="BSDF", socket_type=bpy.types.NodeSocketShader)

    if kind is bpy.types.ShaderNodeBsdfOpenPBR:
        implicit = film is not None and weight is None
        return shader(supplied | ({FILM_WEIGHT: 1.0} if implicit else {}))

    native = {name: value for name, value in supplied.items() if name != FILM_WEIGHT}
    if thickness is None or weight is None or weight == 1.0 or thickness == 0.0:
        return shader(native)
    return mix_shader(weight, shader(native | {FILM_THICKNESS: 0.0}), shader(native))


def bsdf_group(key: Key, editable: Mapping[str, Value | Socket], build: Callable[[Mapping[str, Expr]], Expr], /, *, kind: Bsdf = bpy.types.ShaderNodeBsdfPrincipled) -> Outcome[NodeGroup]:
    """Builds a private surface group. Native input names with `None` use stock defaults."""

    def control(name: str, setting: Value | Socket, /) -> Socket:
        if isinstance(setting, Socket):
            return setting
        return Socket(key="_".join(map(str.lower, words(name))), kind=StockInput(node=bpy.types.ShaderNodeBsdfOpenPBR if name == FILM_WEIGHT else kind, input=name), name=name, default_value=setting)

    output = Socket(key="surface", kind=bpy.types.NodeSocketShader)
    interface = Interface(inputs=tuple(starmap(control, editable.items())), outputs=(output,))

    def authored(native: Interface) -> Outcome[NodeGroup]:
        shader = build(dict(zip(editable, map(group_input, native.inputs), strict=True)))
        return built(key, native, {output.key: shader}, bpy.types.ShaderNodeTree).map(lambda group: msgspec.structs.replace(group, single=False))

    return interface.resolved().bind(authored)


def bump(height: Term, /, *, distance: Term | None = None, strength: Term | None = None, normal: Term | None = None, filter_width: float | None = None) -> Expr:
    """Perturbs a shading normal at the given scene-unit distance and pixel filter width."""
    inputs = (("Height", height), ("Distance", distance), ("Strength", strength), ("Normal", normal), ("Filter Width", filter_width))
    return Expr(kind=bpy.types.ShaderNodeBump, inputs=tuple((name, value) for name, value in inputs if value is not None), socket=0, socket_type=bpy.types.NodeSocketVector)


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
    method: Literal["BUMP", "DISPLACEMENT", "BOTH"] | None = None,
    aovs: Iterable[Expr] = (),
    scope: Option[ExitStack] = NOTHING,
) -> Outcome[bpy.types.Material]:
    """Installs an editable surface and optional displacement in an owned material tree."""
    output = Expr(
        kind=bpy.types.ShaderNodeOutputMaterial,
        inputs=(("Surface", shader), *((("Displacement", displacement),) if displacement is not None else ())),
        members={"is_active_output": True},
        key=Some(OUTPUTS),
    )
    mode = method if method is not None else ("BOTH" if displacement is not None else DISPLACEMENT_METHOD.prop.default)
    with ExitStack() as rollback:
        return retained(
            joined(lambda graph, tree: reconciled(graph, tree, identity, scope=Some(rollback)), lowered(bpy.types.ShaderNodeTree, output, *aovs), tree_of(held))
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


__all__ = ["Bsdf", "ThinFilm", "bsdf", "bsdf_group", "bsdf_inputs", "bsdf_socket", "bump", "color_matrix", "displacement", "mix_shader", "shading_vector", "surface", "tangent_normal", "uv_frame"]
