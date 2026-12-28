"""Closures of Blender in the terms of OpenPBR, both ways, with films over part of them and metals of a measured index."""

from collections.abc import Iterable, Mapping
from functools import cache
from itertools import starmap
from types import MappingProxyType
from typing import Final

import bpy
from expression import Ok, option

from rasm.datablocks.rna.structs import rna_definition
from rasm.datablocks.rna.values import Value
from rasm.materials.surfaces.inputs import arithmetic, lanes, product, unit_factor
from rasm.nodes.expressions.values import broadcast, combine_color, Expr, Input
from rasm.nodes.interfaces.sockets import NodeInput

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


def ports(terms: Iterable[tuple[str, Input]], /) -> dict[str, Input]:
    """Collects the terms that are stated."""
    return {name: term for name, term in terms if term is not None}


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
    red, green, blue = (arithmetic("POWER", lane, 0.5) for lane in lanes(color))
    return combine_color(red, green, blue) if isinstance(color, Expr) else (red, green, blue, 1.0)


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


def closure_openpbr(kind: type[bpy.types.Node], native: Mapping[str, Input], /, *, members: Mapping[str, Value] = MappingProxyType({})) -> tuple[dict[str, Input], str]:
    """States what a closure of Blender scatters or gives off in the terms of OpenPBR.

    A stretched highlight follows `geometry_tangent` turned by `tangent_turns`, around the object's own Z
    where the tangent is missing. `conductor_weight` is stated where the specular weight dims no metal.

    Args:
        kind: Class of the node.
        native: Terms by socket name, an unlinked direction as `None`.
        members: Settings of the node.

    Returns:
        Terms, those left at OpenPBR's own default missing, and what they leave out of the closure, blank where both shade alike.
    """
    read = native.get
    color, facing = read("Color"), {"geometry_normal": read("Normal")}
    matte: dict[str, Input] = {"base_color": color, "specular_weight": 0.0, **facing}
    match kind:
        case bpy.types.ShaderNodeBsdfOpenPBR:
            return {openpbr_term(name): term for name, term in native.items()}, ""
        case bpy.types.ShaderNodeBsdfPrincipled:
            shine = {"specular_weight": product(read("Specular IOR Level", 0.5), 2.0), "specular_ior": read("IOR"), "conductor_weight": 1.0}
            return {**principled_openpbr(native), **shine, "tangent_turns": read("Anisotropic Rotation", 0.0)}, ""
        case bpy.types.ShaderNodeBsdfDiffuse:
            return {**matte, "base_diffuse_roughness": read("Roughness")}, ""
        case bpy.types.ShaderNodeBsdfAnisotropic:
            return {"base_metalness": 1.0, "base_color": color, **_widths(native, crossed=True), **facing}, ""
        case bpy.types.ShaderNodeBsdfMetallic:
            tint = (
                {"base_color": read("Base Color"), "specular_color": read("Edge Tint")} if members.get("fresnel_type") == "F82" else {"base_color": _conductor_color(read("IOR"), read("Extinction"))}
            )
            return {"base_metalness": 1.0, **tint, **_widths(native), **_filmed(native), **facing}, ""
        case bpy.types.ShaderNodeBsdfGlass:
            body = {"transmission_weight": 1.0, "transmission_color": color, "specular_color": color, "specular_ior": read("IOR")}
            return {**body, **_widths(native, crossed=True), **_filmed(native), **facing}, ""
        case bpy.types.ShaderNodeBsdfRefraction:
            return {"transmission_weight": 1.0, "transmission_color": color, "specular_weight": 0.0, "specular_ior": read("IOR"), "specular_roughness": read("Roughness"), **facing}, ""
        case bpy.types.ShaderNodeBsdfTranslucent:
            return {**matte, "geometry_thin_walled": 1.0, "subsurface_weight": 1.0, "subsurface_color": color}, ""
        case bpy.types.ShaderNodeSubsurfaceScattering:
            reach = {"subsurface_radius": read("Scale"), "subsurface_radius_scale": read("Radius"), "subsurface_scatter_anisotropy": read("Anisotropy")}
            return {**matte, "subsurface_weight": 1.0, "subsurface_color": color, **reach}, ""
        case bpy.types.ShaderNodeBsdfSheen:
            return {**matte, "base_weight": 0.0, "fuzz_weight": 1.0, "fuzz_color": color, "fuzz_roughness": read("Roughness")}, ""
        case bpy.types.ShaderNodeEmission:
            return {"emission_color": color, "emission_luminance": read("Strength")}, ""
        case bpy.types.ShaderNodeHoldout:
            return {"geometry_opacity": 0.0}, ""
        case bpy.types.ShaderNodeBsdfTransparent if color is None or color == (1.0, 1.0, 1.0, 1.0):
            return {"geometry_opacity": 0.0}, ""
        case bpy.types.ShaderNodeBsdfTransparent:
            return {"transmission_weight": 1.0, "transmission_color": color, "geometry_thin_walled": 1.0, "specular_weight": 0.0, "specular_ior": 1.0, "specular_roughness": 0.0}, ""
        case _ if color is None:
            return {"geometry_opacity": 0.0}, f"No property describes {rna_definition(kind).name}, so it stands as nothing"
        case _:
            return matte, f"No property describes {rna_definition(kind).name}, so a matte body of its color stands in"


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


def _conductor_color(ior: Input, extinction: Input, /) -> Input:
    """Color of a metal seen head-on, from its complex index of refraction in each band."""
    absorbed = product(extinction, extinction)
    away, toward = (arithmetic("ADD", product(step, step), absorbed) for step in (arithmetic("SUBTRACT", ior, 1.0), arithmetic("ADD", ior, 1.0)))
    return arithmetic("DIVIDE", away, toward)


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
