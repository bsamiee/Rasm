"""Native shader closures, optical relief, and editable material trees."""

from collections.abc import Callable, Iterable, Mapping
from contextlib import ExitStack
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
from ..nodes.terms import End, Expr, group_input, math, Scalar, Term, vector, xyz
from ..nodes.trees import tree_of

type ColorExpr = Annotated[Expr, bpy.types.NodeSocketColor]
type VectorExpr = Annotated[Expr, bpy.types.NodeSocketVector]
type Bsdf = type[bpy.types.ShaderNodeBsdfPrincipled | bpy.types.ShaderNodeBsdfOpenPBR]

DISPLACEMENT_METHOD: Final = Descriptor.of(bpy.types.Material, ("displacement_method",), bpy.types.EnumProperty)
FILM_THICKNESS: Final = "Thin Film Thickness"
FILM_WEIGHT: Final = "Thin Film Weight"


class ThinFilm(msgspec.Struct, frozen=True):
    """Optical film thickness in micrometers, indices of refraction, and coverage."""

    thickness_um: Scalar
    ior: Scalar | None = None
    substrate_ior: Scalar | None = None
    weight: Scalar | None = None

    def inputs(self, kind: Bsdf, /) -> dict[str, Term]:
        """Projects micrometers to the native closure's film thickness units."""
        depth = self.thickness_um
        if kind is bpy.types.ShaderNodeBsdfOpenPBR:
            thickness = depth
        else:
            thickness = 1000.0 * depth if isinstance(depth, int | float) else math("MULTIPLY", depth, 1000.0)
        terms = ((FILM_THICKNESS, thickness), ("Thin Film IOR", self.ior), (ior_input(kind), self.substrate_ior), (FILM_WEIGHT, self.weight))
        return {name: term for name, term in terms if term is not None}


def ior_input(kind: Bsdf, /) -> str:
    """Returns the native substrate index input for the closure."""
    return "Specular IOR" if kind is bpy.types.ShaderNodeBsdfOpenPBR else "IOR"


def _closure(inputs: Mapping[str, Term], kind: Bsdf, /, *, coverage: Term | None, physical_film: bool) -> Expr:
    openpbr = kind is bpy.types.ShaderNodeBsdfOpenPBR
    alpha = "Geometry Opacity" if openpbr else "Alpha"
    opacity = inputs.get(alpha)
    thickness, weight = inputs.get(FILM_THICKNESS), inputs.get(FILM_WEIGHT)
    native = {name: value for name, value in inputs.items() if openpbr or name != FILM_WEIGHT}
    match opacity, coverage:
        case _, None:
            supplied = native
        case None, mask:
            supplied = native | {alpha: mask}
        case ((int() | float() as base), (int() | float() as mask)):
            supplied = native | {alpha: base * mask}
        case base, mask:
            supplied = native | {alpha: math("MULTIPLY", base, mask)}

    def shader(terms: Mapping[str, Term], /) -> Expr:
        return Expr(kind=kind, inputs=tuple(terms.items()), socket="BSDF", socket_type=bpy.types.NodeSocketShader)

    if openpbr:
        if not physical_film or thickness is None or weight is not None:
            return shader(supplied)
        enabled = float(thickness > 0.0) if isinstance(thickness, int | float) else math("GREATER_THAN", thickness, 0.0)
        return shader(supplied | {FILM_WEIGHT: enabled})
    if thickness is None or weight is None or weight == 1.0:
        return shader(supplied)
    bare = shader({**supplied, FILM_THICKNESS: 0.0})
    return bare if weight == 0.0 or thickness == 0.0 else Expr.of(bpy.types.ShaderNodeMixShader, weight, bare, shader(supplied), socket_type=bpy.types.NodeSocketShader)


def bsdf(inputs: Mapping[str, Term], /, *, kind: Bsdf = bpy.types.ShaderNodeBsdfPrincipled, coverage: Term | None = None, film: ThinFilm | None = None) -> Expr:
    """Builds a native closure from socket terms, with independent opacity and film coverage."""
    return _closure({**(film.inputs(kind) if film is not None else {}), **inputs}, kind, coverage=coverage, physical_film=film is not None)


def bsdf_group(
    key: Key,
    editable: Mapping[str, Value],
    /,
    *,
    kind: Bsdf = bpy.types.ShaderNodeBsdfPrincipled,
    inputs: Mapping[str, Term] = MappingProxyType({}),
    compose: Mapping[str, Callable[[Term, Expr], Term]] = MappingProxyType({}),
    coverage: Term | None = None,
    film: ThinFilm | None = None,
) -> Outcome[NodeGroup]:
    """Exposes selected native inputs as controls in each placement's shader group.

    Linked inputs use stock defaults. Composition reads the generated term and the
    control in native socket units.

    Returns:
        A node group with the requested controls, or the unresolved input.
    """
    generated = {**(film.inputs(kind) if film is not None else {}), **inputs}

    def control_default(name: str, default: Value, /) -> Value:
        match default, generated.get(name):
            case None, None if name == FILM_WEIGHT and film is not None:
                return float(film.thickness_um > 0.0) if isinstance(film.thickness_um, int | float) else 1.0
            case None, value if not isinstance(value, Expr | End) and name not in compose:
                return value
            case _:
                return default

    output = Socket(key="surface", kind=bpy.types.NodeSocketShader)
    interface = Interface(
        inputs=tuple(
            Socket(
                key="_".join(map(str.lower, words(name))),
                kind=StockInput(node=bpy.types.ShaderNodeBsdfOpenPBR if name == FILM_WEIGHT else kind, input=name),
                name=name,
                default_value=control_default(name, default),
            )
            for name, default in editable.items()
        ),
        outputs=(output,),
    )

    def authored(native: Interface) -> Outcome[NodeGroup]:
        controls = {
            name: combine(generated[name], control) if name in generated and (combine := compose.get(name)) is not None else control
            for name, socket in zip(editable, native.inputs, strict=True)
            for control in (group_input(socket.key, socket.refined),)
        }
        shader = _closure(generated | controls, kind, coverage=coverage, physical_film=film is not None)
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


__all__ = ["Bsdf", "ThinFilm", "bsdf", "bsdf_group", "bump", "color_matrix", "displacement", "ior_input", "shading_vector", "surface", "tangent_normal", "uv_frame"]
