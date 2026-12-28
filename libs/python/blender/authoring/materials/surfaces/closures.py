"""Closures of Blender in the terms of OpenPBR, both ways, with films over part of them and metals of a measured index."""

from collections.abc import Iterator, Mapping
from functools import cache
from itertools import starmap
from math import tau
from types import MappingProxyType
from typing import Final

import bpy
from expression import Ok, option
import numpy
from numpy.typing import NDArray

from rasm.datablocks.rna.structs import rna_definition
from rasm.datablocks.rna.values import Value
from rasm.materials.surfaces.inputs import arithmetic, lanes, ports, product, unit_factor
from rasm.materials.surfaces.normals import geometry_normal, tangent_normal
from rasm.nodes.expressions.values import broadcast, combine_color, Expr, Input, vector_math, vector_rotate
from rasm.nodes.interfaces.sockets import NodeInput
from rasm.textures.materials.mixtures import LIGHT, TERMS

# --- [VALUES] ---------------------------------------------------------------------------

PRINCIPLED_INPUTS: Final[Mapping[str, str | None]] = MappingProxyType({
    "base_weight": None,
    "base_metalness": "Metallic",
    "base_diffuse_roughness": "Diffuse Roughness",
    "specular_weight": "Specular IOR Level",
    "specular_color": "Specular Tint",
    "specular_roughness": "Roughness",
    "specular_roughness_anisotropy": "Anisotropic",
    "specular_ior": "IOR",
    "transmission_color": None,
    "transmission_depth": None,
    "transmission_scatter": None,
    "transmission_scatter_anisotropy": None,
    "subsurface_color": None,
    "subsurface_radius": "Subsurface Scale",
    "subsurface_radius_scale": "Subsurface Radius",
    "subsurface_scatter_anisotropy": "Subsurface Anisotropy",
    "coat_color": "Coat Tint",
    "coat_roughness_anisotropy": None,
    "coat_darkening": None,
    "fuzz_weight": "Sheen Weight",
    "fuzz_color": "Sheen Tint",
    "fuzz_roughness": "Sheen Roughness",
    "emission_luminance": "Emission Strength",
    "thin_film_weight": None,
    "geometry_opacity": "Alpha",
    "geometry_thin_walled": "Thin Wall",
    "geometry_normal": "Normal",
    "geometry_tangent": "Tangent",
    "geometry_coat_normal": "Coat Normal",
    "geometry_coat_tangent": None,
})
"""Inputs of a Principled BSDF by the OpenPBR term they share, `None` for one it lacks. Any other goes by the same name."""
_PRINCIPLED_UNITS: Final[Mapping[str, float]] = MappingProxyType({"specular_weight": 0.5, "thin_film_thickness": 1000.0})

# --- [TYPES] ----------------------------------------------------------------------------

type Bsdf = type[bpy.types.ShaderNodeBsdfPrincipled | bpy.types.ShaderNodeBsdfOpenPBR]


# --- [OPERATIONS] -----------------------------------------------------------------------

# --- [TERMS]


def openpbr_role(term: str, /) -> str:
    """Names the input of a term in the OpenPBR specification, as `specular_ior` names `Specular IOR`."""
    return " ".join(word.upper() if word == "ior" else word.capitalize() for word in term.split("_"))


def openpbr_term(role: str, /) -> str:
    """Names the specification term of an input."""
    return role.lower().replace(" ", "_")


@cache
def is_length(term: str, /) -> bool:
    """Whether Blender takes an OpenPBR term in units of the scene."""
    return NodeInput(node=bpy.types.ShaderNodeBsdfOpenPBR, input=openpbr_role(term)).socket_type is bpy.types.NodeSocketFloatDistance


def usual_value(kind: Bsdf, term: str, /) -> Input:
    """Value an OpenPBR term has where a closure is left as Blender makes it, that of OpenPBR for one the closure lacks."""
    socket = PRINCIPLED_INPUTS.get(term, openpbr_role(term)) if kind is bpy.types.ShaderNodeBsdfPrincipled else None
    value = stock_default(bpy.types.ShaderNodeBsdfOpenPBR, openpbr_role(term)) if socket is None else stock_default(kind, socket)
    return arithmetic("DIVIDE", value, _PRINCIPLED_UNITS[term]) if socket is not None and term in _PRINCIPLED_UNITS else value


def bsdf_inputs(kind: Bsdf, terms: Mapping[str, Input], /) -> dict[str, Input]:
    """States OpenPBR terms by the inputs of a closure, in the units each one takes."""
    stated = ports(terms.items())
    if kind is bpy.types.ShaderNodeBsdfOpenPBR:
        return {openpbr_role(term): value for term, value in stated.items()}

    def held(term: str, /) -> Input:
        return stated[term] if term in stated else usual_value(kind, term)

    weight, amount, radius = stated.get("base_weight", 1.0), stated.get("specular_roughness_anisotropy", 0.0), stated.get("subsurface_radius_scale")
    stretch = arithmetic("MINIMUM", amount, 0.9)
    fitted = {
        **stated,
        **({} if weight == 1.0 else {"base_color": product(held("base_color"), weight)}),
        **(
            {}
            if amount == 0.0
            else {"specular_roughness": arithmetic("DIVIDE", held("specular_roughness"), stretch_gain(stretch)), "specular_roughness_anisotropy": arithmetic("DIVIDE", stretch, 0.9)}
        ),
        **({} if radius is None else {"subsurface_radius_scale": broadcast(radius, bpy.types.NodeSocketVector)}),
    }
    sockets = {term: PRINCIPLED_INPUTS.get(term, openpbr_role(term)) for term in fitted}
    return {socket: product(fitted[term], _PRINCIPLED_UNITS[term]) if term in _PRINCIPLED_UNITS else fitted[term] for term, socket in sockets.items() if socket is not None}


def principled_openpbr(native: Mapping[str, Input], /) -> dict[str, Input]:
    """States the inputs of a Principled BSDF as the OpenPBR terms that shade alike.

    Lengths stay in scene units, the film turns to micrometers, and emission keeps the unit Blender renders it in.
    What OpenPBR adds under a coat has no term here: it bends light at the coat and roughens what lies below.
    A solid body takes its color at two surfaces, which Principled spreads over both and OpenPBR puts on each.

    Args:
        native: Terms by socket name, an unlinked direction left out.

    Returns:
        Terms by the name OpenPBR gives them, those left at OpenPBR's own default missing.
    """

    def read(name: str, /) -> Input:
        return option.of_optional(native.get(name)).default_with(lambda: stock_default(bpy.types.ShaderNodeBsdfPrincipled, name))

    terms = {socket: term for term, socket in PRINCIPLED_INPUTS.items()}
    shared = {terms.get(name, openpbr_term(name)): term for name, term in native.items() if term is not None and name not in {"Anisotropic Rotation", "Subsurface IOR"}}
    level, index, metallic, clear = (read(name) for name in ("Specular IOR Level", "IOR", "Metallic", "Transmission Weight"))
    stretch, thickness, radius = product(read("Anisotropic"), 0.9), product(read("Thin Film Thickness"), 0.001), read("Subsurface Radius")
    return {
        **shared,
        **_reflectance(level, index, plain=metallic == 0.0 or clear != 0.0),
        "specular_roughness": product(read("Roughness"), stretch_gain(stretch)),
        "specular_roughness_anisotropy": stretch,
        "transmission_color": read("Base Color") if native.get("Thin Wall") is True else _root(read("Base Color")),
        "subsurface_color": read("Base Color"),
        **_reach(radius, read("Subsurface Scale")),
        "coat_darkening": 0.0,
        "geometry_coat_normal": option.of_optional(native.get("Coat Normal")).default_value(native.get("Normal")),
        "thin_film_weight": float(thickness > 0.0) if isinstance(thickness, int | float) else 1.0,
        "thin_film_thickness": thickness,
        "thin_film_ior": read("Thin Film IOR"),
    }


def _reach(radius: Input, scale: Input, /) -> dict[str, Input]:
    """States how far light goes below a surface by its longest lane, as OpenPBR holds the lanes to that at most."""
    match radius:
        case (int() | float() as red, int() | float() as green, int() | float() as blue) if (longest := max(red, green, blue)) > 0.0:
            return {"subsurface_radius": product(scale, longest), "subsurface_radius_scale": (red / longest, green / longest, blue / longest)}
        case _:
            return {}


def _root(color: Input, /) -> Input:
    """Square root of a color, its alpha at 1."""
    match color:
        case (int() | float() as red, int() | float() as green, int() | float() as blue, *_):
            return red**0.5, green**0.5, blue**0.5, 1.0
        case _:
            return combine_color(*(arithmetic("POWER", lane, 0.5) for lane in lanes(color)))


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


def closure_openpbr(kind: type[bpy.types.Node], native: Mapping[str, Input], /, *, members: Mapping[str, Value] = MappingProxyType({})) -> tuple[dict[str, Input], tuple[str, ...]]:
    """States what a closure of Blender scatters or gives off in the terms of OpenPBR.

    A stretched highlight follows `geometry_tangent` turned by `tangent_turns`, around the object's own Z
    where the tangent is missing. `conductor_weight` is stated where the specular weight dims no metal.

    Args:
        kind: Class of the node.
        native: Terms by socket name, an unlinked direction as `None`.
        members: Settings of the node.

    Returns:
        Terms, those left at OpenPBR's own default missing, and a sentence for each way they shade otherwise than the closure.
    """
    read, unlike = native.get, _unlike(kind, native, members)
    color, facing = read("Color"), {"geometry_normal": read("Normal")}
    matte: dict[str, Input] = {"base_color": color, "specular_weight": 0.0, **facing}
    match kind:
        case bpy.types.ShaderNodeBsdfOpenPBR:
            return {openpbr_term(name): term for name, term in native.items()}, unlike
        case bpy.types.ShaderNodeBsdfPrincipled:
            shine = {"specular_weight": product(read("Specular IOR Level", 0.5), 2.0), "specular_ior": read("IOR"), "conductor_weight": 1.0}
            return {**principled_openpbr(native), **shine, "tangent_turns": read("Anisotropic Rotation", 0.0)}, unlike
        case bpy.types.ShaderNodeBsdfDiffuse:
            return {**matte, "base_diffuse_roughness": read("Roughness")}, unlike
        case bpy.types.ShaderNodeBsdfAnisotropic:
            return {"base_metalness": 1.0, "base_color": color, **_widths(native, crossed=True), **facing}, unlike
        case bpy.types.ShaderNodeBsdfMetallic:
            tints = (read("Base Color"), read("Edge Tint")) if members.get("fresnel_type") == "F82" else conductor_colors(read("IOR"), read("Extinction"))
            return {"base_metalness": 1.0, "base_color": tints[0], "specular_color": tints[1], **_widths(native), **_filmed(native), **facing}, unlike
        case bpy.types.ShaderNodeBsdfGlass:
            body = {"transmission_weight": 1.0, "transmission_color": color, "specular_color": color, "specular_ior": read("IOR")}
            return {**body, **_widths(native, crossed=True), **_filmed(native), **facing}, unlike
        case bpy.types.ShaderNodeBsdfRefraction:
            return {"transmission_weight": 1.0, "transmission_color": color, "specular_weight": 0.0, "specular_ior": read("IOR"), "specular_roughness": read("Roughness"), **facing}, unlike
        case bpy.types.ShaderNodeBsdfTranslucent:
            return {**matte, "geometry_thin_walled": 1.0, "subsurface_weight": 1.0, "subsurface_color": color}, unlike
        case bpy.types.ShaderNodeSubsurfaceScattering:
            reach = {"subsurface_radius": read("Scale"), "subsurface_radius_scale": read("Radius"), "subsurface_scatter_anisotropy": read("Anisotropy")}
            return {**matte, "subsurface_weight": 1.0, "subsurface_color": color, **reach}, unlike
        case bpy.types.ShaderNodeBsdfSheen:
            return {**matte, "base_weight": 0.0, "fuzz_weight": 1.0, "fuzz_color": color, "fuzz_roughness": read("Roughness")}, unlike
        case bpy.types.ShaderNodeEmission:
            return {"emission_color": color, "emission_luminance": read("Strength")}, unlike
        case bpy.types.ShaderNodeHoldout:
            return {"geometry_opacity": 0.0}, unlike
        case bpy.types.ShaderNodeBsdfTransparent if color is None or color == (1.0, 1.0, 1.0, 1.0):
            return {"geometry_opacity": 0.0}, unlike
        case bpy.types.ShaderNodeBsdfTransparent:
            return {"transmission_weight": 1.0, "transmission_color": color, "geometry_thin_walled": 1.0, "specular_weight": 0.0, "specular_ior": 1.0, "specular_roughness": 0.0}, unlike
        case _ if color is None:
            return {"geometry_opacity": 0.0}, (f"No property describes {rna_definition(kind).name}, so it stands as nothing",)
        case _:
            return matte, (f"No property describes {rna_definition(kind).name}, so a matte body of its color stands in",)


def _unlike(kind: type[bpy.types.Node], native: Mapping[str, Input], members: Mapping[str, Value], /) -> tuple[str, ...]:
    """Names each way OpenPBR shades otherwise than a closure with these inputs."""
    principled, below = kind is bpy.types.ShaderNodeBsdfPrincipled, kind is bpy.types.ShaderNodeSubsurfaceScattering
    coated, clear, fleshy = (principled and native.get(f"{name} Weight", 0.0) != 0.0 for name in ("Coat", "Transmission", "Subsurface"))
    rows = (
        (coated, "OpenPBR bends light at the coat, and lets a rough coat spread the highlight below it"),
        (clear and native.get("Specular IOR Level", 0.5) != 0.5, "OpenPBR changes what passes through a body with what its surface reflects"),
        (fleshy and members.get("subsurface_method") == "RANDOM_WALK_SKIN", "OpenPBR has no index of refraction for the light that enters skin"),
        (below and any(name in native and native[name] != stock_default(kind, name) for name in ("IOR", "Roughness")), "OpenPBR lets light into a scattering body evenly"),
        (members.get("distribution") == "ASHIKHMIN", "OpenPBR has another fiber model than Ashikhmin velvet"),
        (members.get("distribution") in {"ASHIKHMIN_SHIRLEY", "BECKMANN"}, "OpenPBR spreads a highlight by GGX"),
    )
    return tuple(cause for applies, cause in rows if applies)


def _widths(native: Mapping[str, Input], /, *, crossed: bool = False) -> dict[str, Input]:
    """States the two widths of a highlight. A `crossed` closure stretches it across the tangent, by the square of what its anisotropy leaves."""
    roughness, amount, turns = starmap(native.get, (("Roughness", 0.0), ("Anisotropy", 0.0), ("Rotation", 0.0)))
    if amount == 0.0:
        return {"specular_roughness": roughness}
    if crossed:
        narrow = arithmetic("SUBTRACT", 1.0, arithmetic("ABSOLUTE", amount))
        stretch, turns = arithmetic("SUBTRACT", 1.0, product(narrow, narrow)), arithmetic("ADD", turns, product(arithmetic("GREATER_THAN", amount, 0.0), 0.25))
    else:
        stretch = product(amount, 0.9)
    return {"specular_roughness": product(roughness, stretch_gain(stretch)), "specular_roughness_anisotropy": stretch, "geometry_tangent": native.get("Tangent"), "tangent_turns": turns}


def _filmed(native: Mapping[str, Input], /) -> dict[str, Input]:
    """States a film that is there wherever its thickness in nanometers is above 0."""
    thickness = product(native.get("Thin Film Thickness", 0.0), 0.001)
    return {
        "thin_film_weight": float(thickness > 0.0) if isinstance(thickness, int | float) else arithmetic("GREATER_THAN", thickness, 0.0),
        "thin_film_thickness": thickness,
        "thin_film_ior": native.get("Thin Film IOR"),
    }


def conductor_colors(ior: Input, extinction: Input, /) -> tuple[Input, Input]:
    """Colors of a metal from its complex index of refraction in each band: seen head-on, and the tint OpenPBR multiplies them by at the angle whose cosine is a seventh."""

    def projected[V: (NDArray[numpy.float64], Expr)](n: V, k: V, /) -> tuple[V, V]:
        cosine, sine2, n2, k2 = 1.0 / 7.0, 48.0 / 49.0, n * n, k * k
        facing = 1.0 - 4.0 * n / (n2 + 2.0 * n + 1.0 + k2)
        held = n2 - k2 - sine2
        span = (held * held + 4.0 * n2 * k2) ** 0.5
        lean = 2.0 * cosine * (0.5 * (span + held) + 1e-9) ** 0.5
        across = (span + cosine**2 - lean) / (span + cosine**2 + lean)
        along = (cosine**2 * span + sine2**2 - lean * sine2) / (cosine**2 * span + sine2**2 + lean * sine2)
        return facing, 0.5 * across * (1.0 + along) / (facing + (1.0 - facing) * (1.0 - cosine) ** 5)

    if isinstance(ior, tuple) and isinstance(extinction, tuple):
        red, edge = (numpy.clip(color, 0.0, 1.0).tolist() for color in projected(numpy.array(ior[:3], numpy.float64), numpy.array(extinction[:3], numpy.float64)))
        return (*red, 1.0), (*edge, 1.0)
    facing, tint = projected(vector_math("MAXIMUM", ior, 0.0), vector_math("MAXIMUM", extinction, 0.0))
    return combine_color(*(unit_factor(lane) for lane in lanes(facing))), combine_color(*(unit_factor(lane) for lane in lanes(tint)))


@cache
def stock_default(kind: type[bpy.types.Node], name: str, /) -> Value:
    """Reads the default of a native shader input."""
    match NodeInput(node=kind, input=name).declared():
        case Ok(socket):
            return socket.default_value
        case issue:
            raise LookupError(kind, name, issue)


# --- [PARTS]


def closures(shader: Input, /) -> dict[Expr, Input[float]]:
    """Follows a shader through what it mixes and adds down to its closures, with the share of the surface each covers."""

    def covering(held: Input, area: Input[float], /) -> Iterator[tuple[Expr, Input[float]]]:
        match held:
            case Expr(kind=bpy.types.ShaderNodeMixShader, inputs=inputs):
                sides = dict(inputs)
                share = unit_factor(sides.get(0, 0.5))
                yield from covering(sides.get(1), product(area, arithmetic("SUBTRACT", 1.0, share)))
                yield from covering(sides.get(2), product(area, share))
            case Expr(kind=bpy.types.ShaderNodeAddShader, inputs=inputs):
                for _, term in inputs:
                    yield from covering(term, area)
            case Expr():
                yield held, area
            case _:
                return

    found = dict[Expr, Input[float]]()
    for closure, area in covering(shader, 1.0):
        found[closure] = arithmetic("ADD", found[closure], area) if closure in found else area
    return {closure: area for closure, area in found.items() if area != 0.0}


def closure_lanes(closure: Expr, uv_map: str, /) -> dict[str, tuple[Input[float], ...]]:
    """States a closure in the terms surfaces are mixed in, lane by lane, its directions in the frame of a UV map. Terms of one value share their lanes, so a bake samples them once."""
    terms, _ = closure_openpbr(closure.kind, {str(name): term for name, term in closure.inputs}, members=closure.members)
    outward = geometry_normal()
    u, v = (tangent_normal(axis, uv_map=uv_map, signed=True) for axis in ((1.0, 0.0, 0.0), (0.0, 1.0, 0.0)))

    @cache
    def apart(term: Input, count: int, /) -> tuple[Input[float], ...]:
        match term:
            case Expr(socket_type=bpy.types.NodeSocketColor | bpy.types.NodeSocketVector) | tuple():
                return lanes(term)[:count]
            case Expr() | int() | float():
                return (term,) * count
            case _:
                raise TypeError(term)

    def number(name: str, usual: float = 0.0, /) -> Input[float]:
        return usual if terms.get(name) is None else apart(terms[name], 1)[0]

    def stretched(lobe: str, tangent: Input, turns: Input[float], /) -> tuple[Input[float], ...]:
        """Turns the stretch of a highlight into a vector at twice its angle from U. Without a tangent it runs around the object's own Z."""
        amount = number(f"{lobe}_roughness_anisotropy")
        if amount == 0.0:
            return 0.0, 0.0
        axis = Expr.of(bpy.types.ShaderNodeTangent, socket_type=bpy.types.NodeSocketVector, members={"direction_type": "RADIAL", "axis": "Z"}) if tangent is None else tangent
        turned = axis if turns == 0.0 else vector_rotate(axis, product(turns, tau), outward)
        angle = arithmetic("MULTIPLY", 2.0, arithmetic("ARCTAN2", vector_math("DOT_PRODUCT", turned, v), vector_math("DOT_PRODUCT", turned, u)))
        return tuple(product(amount, arithmetic(part, angle)) for part in ("COSINE", "SINE"))

    stated = {name: apart(terms[name], len(usual)) for name, usual in TERMS.items() if terms.get(name) is not None}
    if not stated.keys() - LIGHT:
        return stated
    spread = terms.get("subsurface_radius_scale")
    return {
        **stated,
        **{name: tuple(vector_math("DOT_PRODUCT", normal, axis) for axis in (u, v, outward)) for name in ("geometry_normal", "geometry_coat_normal") if (normal := terms.get(name)) is not None},
        "stretch": stretched("specular", terms.get("geometry_tangent"), number("tangent_turns")),
        "coat_stretch": stretched("coat", terms.get("geometry_coat_tangent"), 0.0),
        **({} if spread is None else {"subsurface_reach": tuple(product(lane, number("subsurface_radius", 1.0)) for lane in apart(spread, 3))}),
        "dispersion": (arithmetic("DIVIDE", number("transmission_dispersion_scale"), number("transmission_dispersion_abbe_number", 20.0)),),
    }


# --- [SHADERS]


def mix_shader(factor: Input, uncovered: Expr, covered: Expr, /) -> Expr:
    """Covers a share of a shader with another."""
    match factor:
        case int() | float() if factor <= 0.0:
            return uncovered
        case int() | float() if factor >= 1.0:
            return covered
        case _:
            return Expr.of(bpy.types.ShaderNodeMixShader, factor, uncovered, covered, socket_type=bpy.types.NodeSocketShader)


def bsdf(terms: Mapping[str, Input], /, *, kind: Bsdf = bpy.types.ShaderNodeBsdfPrincipled) -> Expr:
    """Builds a closure from OpenPBR terms, lengths in units of the scene and the film in micrometers."""
    native = bsdf_inputs(kind, terms)
    return _shader(kind, native) if kind is bpy.types.ShaderNodeBsdfOpenPBR else _under_film(kind, native, terms.get("thin_film_weight"))


def conductor_bsdf(ior: Input, extinction: Input, terms: Mapping[str, Input], /) -> Expr:
    """Builds a metal from its index of refraction in each band, with the highlight, film and opacity that OpenPBR terms state."""
    shared = ("specular_roughness", "thin_film_", "geometry_normal", "geometry_tangent")
    lobe = bsdf_inputs(bpy.types.ShaderNodeBsdfPrincipled, {name: term for name, term in terms.items() if name.startswith(shared)})
    native = {"IOR": ior, "Extinction": extinction, **{"Anisotropy" if name == "Anisotropic" else name: term for name, term in lobe.items()}}
    shader = _under_film(bpy.types.ShaderNodeBsdfMetallic, native, terms.get("thin_film_weight"), fresnel_type="PHYSICAL_CONDUCTOR")
    return mix_shader(terms.get("geometry_opacity", 1.0), Expr.of(bpy.types.ShaderNodeBsdfTransparent, socket_type=bpy.types.NodeSocketShader), shader)


def _shader(kind: Bsdf | type[bpy.types.ShaderNodeBsdfMetallic], native: Mapping[str, Input], /, **members: Value) -> Expr:
    return Expr(kind=kind, inputs=tuple(native.items()), members=members, socket="BSDF", socket_type=bpy.types.NodeSocketShader)


def _under_film(kind: Bsdf | type[bpy.types.ShaderNodeBsdfMetallic], native: Mapping[str, Input], weight: Input, /, **members: Value) -> Expr:
    """Lays its film over a share of a closure that takes a thickness alone."""
    share = 0.0 if weight is None or native.get("Thin Film Thickness") in {None, 0.0} else unit_factor(weight)
    bare = {name: term for name, term in native.items() if not name.startswith("Thin Film")}
    return mix_shader(share, _shader(kind, bare, **members), _shader(kind, native, **members))


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
