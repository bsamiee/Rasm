"""Principled and OpenPBR BSDF inputs, metallic reflection and thin films."""

from collections.abc import Iterable, Mapping
from functools import cache
from types import MappingProxyType
from typing import Annotated, Final, Self

import bpy
from expression import Ok, option
import msgspec

from rasm.datablocks.rna.values import Value
from rasm.materials.surfaces.inputs import arithmetic, product, unit_factor
from rasm.nodes.expressions.values import broadcast, Expr, Input, mix
from rasm.nodes.interfaces.sockets import NodeInput

# --- [VALUES] ---------------------------------------------------------------------------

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

# --- [TYPES] ----------------------------------------------------------------------------

type Bsdf = type[bpy.types.ShaderNodeBsdfPrincipled | bpy.types.ShaderNodeBsdfOpenPBR]


class ThinFilm(msgspec.Struct, frozen=True):
    """An optical film in micrometers with its own index of refraction and area weight."""

    thickness_um: Annotated[Input, FILM_THICKNESS]
    ior: Annotated[Input, "Thin Film IOR"] = None
    weight: Annotated[Input, FILM_WEIGHT] = None

    @classmethod
    def from_inputs(cls, kind: Bsdf, native: Mapping[str, Input], /) -> Self | None:
        """Resolves authored film inputs from a native closure in micrometers."""
        thickness, weight = native.get(FILM_THICKNESS), native.get(FILM_WEIGHT)
        if thickness is None and weight is None:
            return None
        micrometers, area = (1.0, stock_default(kind, FILM_WEIGHT)) if kind is bpy.types.ShaderNodeBsdfOpenPBR else (0.001, 1.0)
        return cls(product(input_value(kind, FILM_THICKNESS, native), micrometers), input_value(kind, "Thin Film IOR", native), unit_factor(area if weight is None else weight))

    def inputs(self, kind: Bsdf, /) -> dict[str, Input]:
        """Projects micrometers to the native closure's film thickness units."""
        return bsdf_inputs(kind, ((FILM_THICKNESS, self.thickness_um), ("Thin Film IOR", self.ior), (FILM_WEIGHT, 1.0 if self.weight is None else self.weight)))


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [SOCKETS]


def ports(terms: Iterable[tuple[str | None, Input]], /) -> dict[str, Input]:
    """Collects supplied terms for available native sockets."""
    return {name: term for name, term in terms if name is not None and term is not None}


def openpbr_role(term: str, /) -> str:
    """Names the input role of a term in the OpenPBR specification, as `specular_ior` names `Specular IOR`."""
    return " ".join(word.upper() if word == "ior" else word.capitalize() for word in term.split("_"))


def openpbr_term(role: str, /) -> str:
    """Names the specification term of an input role."""
    return role.lower().replace(" ", "_")


def bsdf_socket(kind: Bsdf, openpbr_name: str, /) -> str | None:
    """Returns the native input name for an OpenPBR input role, when supported."""
    return PRINCIPLED_INPUTS.get(openpbr_name, openpbr_name) if kind is bpy.types.ShaderNodeBsdfPrincipled else openpbr_name


def socket_name(kind: Bsdf, role: str, /) -> str:
    """Resolve a shader role to its native socket name."""
    return bsdf_socket(kind, role) or role


def input_value(kind: Bsdf, role: str, native: Mapping[str, Input], /) -> Input:
    """Read a shader input or the node's default for the selected BSDF."""
    socket = socket_name(kind, role)
    return option.of_optional(native.get(socket)).default_with(lambda: stock_default(kind, socket))


def bsdf_inputs(kind: Bsdf, roles: Iterable[tuple[str | None, Input]], /) -> dict[str, Input]:
    """Projects shared roles and units using the destination closure's native inputs."""
    supplied = ports(roles)
    if kind is bpy.types.ShaderNodeBsdfOpenPBR:
        return supplied
    if (weight := supplied.get("Base Weight")) not in {None, 1.0}:
        color = option.of_optional(supplied.get("Base Color")).default_with(lambda: stock_default(kind, "Base Color"))
        supplied = supplied | {"Base Color": mix(1.0, color, weight, blend="MULTIPLY", socket_type=bpy.types.NodeSocketColor)}
    if (radius := supplied.get("Subsurface Radius Scale")) is not None:
        supplied = supplied | {"Subsurface Radius Scale": broadcast(radius, bpy.types.NodeSocketVector)}
    scale = {FILM_THICKNESS: 1000.0, "Specular Weight": 0.5}
    return ports((bsdf_socket(kind, role), product(term, scale.get(role, 1.0))) for role, term in supplied.items())


def principled_openpbr(native: Mapping[str, Input], /) -> dict[str, Input]:
    """States the inputs of a Principled BSDF as the OpenPBR terms that shade alike.

    Lengths stay in scene units, the film turns to micrometers, and emission keeps the unit Blender renders it in.
    What OpenPBR adds under a coat has no term here: it bends light at the coat and roughens what lies below.

    Args:
        native: Terms by socket name, an unlinked direction left out.

    Returns:
        Terms by the name OpenPBR gives them, those left at OpenPBR's own default missing.
    """

    def read(name: str, /) -> Input:
        return option.of_optional(native.get(name)).default_with(lambda: stock_default(bpy.types.ShaderNodeBsdfPrincipled, name))

    roles = {socket: role for role, socket in PRINCIPLED_INPUTS.items()}
    shared = {openpbr_term(roles.get(name, name)): term for name, term in native.items() if term is not None and name not in {"Anisotropic Rotation", "Subsurface IOR"}}
    level, index, metallic, clear = (read(name) for name in ("Specular IOR Level", "IOR", "Metallic", "Transmission Weight"))
    stretch, thickness, radius = product(read("Anisotropic"), 0.9), product(read(FILM_THICKNESS), 0.001), read("Subsurface Radius")
    reach = max(radius) if isinstance(radius, tuple) else 1.0
    return {
        **shared,
        **_reflectance(level, index, plain=metallic == 0.0 or clear != 0.0),
        "specular_roughness": product(read("Roughness"), stretch_gain(stretch)),
        "specular_roughness_anisotropy": stretch,
        "transmission_color": read("Base Color"),
        "subsurface_color": read("Base Color"),
        **({"subsurface_radius": product(read("Subsurface Scale"), reach), "subsurface_radius_scale": tuple(lane / reach for lane in radius)} if isinstance(radius, tuple) and reach > 0.0 else {}),
        "coat_darkening": 0.0,
        "geometry_coat_normal": option.of_optional(native.get("Coat Normal")).default_value(native.get("Normal")),
        "thin_film_weight": float(thickness > 0.0) if isinstance(thickness, int | float) else 1.0,
        "thin_film_thickness": thickness,
        "thin_film_ior": read("Thin Film IOR"),
    }


def _reflectance(level: Input, index: Input, /, *, plain: bool) -> dict[str, Input]:
    """States how much a dielectric reflects as a weight, or in its index beside a metal, which that weight would dim too."""
    if level == 0.5 or plain:
        return {"specular_weight": product(level, 2.0), "specular_ior": index}
    step = arithmetic("MULTIPLY", arithmetic("SQRT", product(level, 2.0)), arithmetic("DIVIDE", arithmetic("SUBTRACT", index, 1.0), arithmetic("ADD", index, 1.0)))
    return {"specular_weight": 1.0, "specular_ior": arithmetic("DIVIDE", arithmetic("ADD", 1.0, step), arithmetic("SUBTRACT", 1.0, step))}


def stretch_gain(anisotropy: Input, /) -> Input:
    """Factor from a roughness that is the geometric mean of both GGX widths to the one OpenPBR stretches."""
    if anisotropy == 0.0:
        return 1.0
    ratio = arithmetic("SUBTRACT", 1.0, anisotropy)
    return arithmetic("POWER", product(arithmetic("ADD", ratio, arithmetic("DIVIDE", 1.0, ratio)), 0.5), 0.25)


@cache
def stock_default(kind: Bsdf, name: str, /) -> Value:
    """Reads the default of a native shader input."""
    match NodeInput(node=kind, input=name).declared():
        case Ok(socket):
            return socket.default_value
        case issue:
            raise LookupError(kind, name, issue)


# --- [SHADERS]


def mix_shader(factor: Input, uncovered: Expr, covered: Expr, /) -> Expr:
    """Mixes two complete install_surface closures by lateral area fraction."""
    match factor:
        case int() | float() if factor <= 0.0:
            return uncovered
        case int() | float() if factor >= 1.0:
            return covered
        case _:
            return Expr.of(bpy.types.ShaderNodeMixShader, factor, uncovered, covered, socket_type=bpy.types.NodeSocketShader)


def bsdf(inputs: Mapping[str, Input], /, *, kind: Bsdf = bpy.types.ShaderNodeBsdfPrincipled, coverage: Input | None = None, film: ThinFilm | None = None) -> Expr:
    """Builds a BSDF from native socket terms, physical cutout, and optical film."""
    terms = (film.inputs(kind) if film is not None else {}) | ports(inputs.items())
    alpha = bsdf_socket(kind, "Geometry Opacity") or "Geometry Opacity"
    supplied = terms | ({} if coverage is None else {alpha: product(unit_factor(terms.get(alpha, 1.0)), unit_factor(coverage))})
    return _film_area(kind, supplied) if kind is bpy.types.ShaderNodeBsdfPrincipled and FILM_WEIGHT in supplied else _shader(kind, supplied)


def _shader(kind: Bsdf | type[bpy.types.ShaderNodeBsdfMetallic], native: Mapping[str, Input], /, **members: Value) -> Expr:
    return Expr(kind=kind, inputs=tuple(native.items()), members=members, socket="BSDF", socket_type=bpy.types.NodeSocketShader)


def _film_area(kind: Bsdf | type[bpy.types.ShaderNodeBsdfMetallic], supplied: dict[str, Input], /, **members: Value) -> Expr:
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


def conductor_bsdf(
    ior: Input,
    extinction: Input,
    /,
    *,
    roughness: Input,
    anisotropy: Input = None,
    normal: Input = None,
    tangent: Input = None,
    opacity: Input = 1.0,
    film_nm: tuple[Input, Input, Input] = (None, None, None),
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


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ["Bsdf", "ThinFilm", "bsdf", "bsdf_inputs", "bsdf_socket", "conductor_bsdf", "mix_shader", "principled_openpbr", "stock_default", "stretch_gain"]
