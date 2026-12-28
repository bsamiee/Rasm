"""Restate the surface models and single lobes other programs write as the terms of OpenPBR."""

from collections.abc import Callable, Mapping
from math import tau
from types import MappingProxyType
from typing import Final

import bpy
import numpy
from numpy.typing import NDArray

from rasm.materials.interchange.values import frame_axis, PortValue, ReadNode
from rasm.materials.surfaces.closures import conductor_colors, stretch_gain
from rasm.materials.surfaces.inputs import arithmetic, product, value_or
from rasm.materials.surfaces.normals import geometry_normal, tangent_normal
from rasm.nodes.expressions.simplification import simplified
from rasm.nodes.expressions.values import broadcast, Expr, Input, mix, vector_math, vector_rotate
from rasm.textures.materialx.documents import length_units
from rasm.textures.materialx.surfaces import OPENPBR, OPENPBR_LENGTHS

# --- [TYPES] ----------------------------------------------------------------------------

type Terms = dict[str, Input]

# --- [VALUES] ---------------------------------------------------------------------------

_WHITE: Final = (1.0, 1.0, 1.0, 1.0)
_BLACK: Final = (0.0, 0.0, 0.0, 1.0)
_COAT: Final[Mapping[str, Input]] = MappingProxyType({"coat_ior": 1.5, "coat_darkening": 0.0})
"""The one coat of models that state its weight and roughness alone."""
_FIBERS: Final = "OpenPBR has another fiber model, matched by eye"
_SHADED: Final = "Blender finds what is hidden from the light"

# --- [OPERATIONS] -----------------------------------------------------------------------


def _open_pbr(node: ReadNode, /) -> Terms:
    """Reads OpenPBR itself, its lengths in Blender units, its film in micrometers and its light by the scene's white."""
    scene, units = node.scene, length_units()
    lengths = {name: scene.distance(node.inputs[name], units[unit] if unit == "micron" else scene.meters_per_unit, unit) for name, unit in OPENPBR_LENGTHS.items()}
    return {**node.terms, **lengths, "emission_luminance": product(node.terms["emission_luminance"], 1.0 / scene.white_luminance)}


def _standard(node: ReadNode, /) -> Terms:
    """Reads Autodesk Standard Surface."""
    terms, scene = node.terms, node.scene
    metal, stretch, coat_stretch, edge = (terms[name] for name in ("metalness", "specular_anisotropy", "coat_anisotropy", "specular_color"))
    for name, cause in (
        ("transmission_extra_roughness", "OpenPBR has one roughness for what is reflected and what passes"),
        ("coat_affect_color", "OpenPBR darkens below a coat by the coat's own index"),
        ("coat_affect_roughness", "OpenPBR spreads the highlight below a coat by the coat's own roughness"),
        ("sheen", _FIBERS),
    ):
        if terms[name] != 0.0:
            node.told(f"its {name.replace('_', ' ')}", cause)
    red, green, blue = map(node.inputs["opacity"].channel, range(3))
    if not red == green == blue or isinstance(terms["opacity"], Expr):
        node.told("the color of its opacity", "OpenPBR covers every color alike")
    color, tint, share = (node.inputs[name].numbers for name in ("base_color", "specular_color", "base"))
    if metal == 1.0 and color is not None and tint is not None:
        edge = _gulbrandsen(color[:3] * (1.0 if share is None else share), tint[:3])
    elif metal != 0.0 and edge != _WHITE:
        node.told("the edge color of its metal", "One color tints the highlight of the metal and of what is beside it")
    return {
        **node.named(base_weight="base", base_color="base_color", base_diffuse_roughness="diffuse_roughness", base_metalness="metalness", specular_ior="specular_IOR"),
        **node.named(transmission_weight="transmission", transmission_color="transmission_color", transmission_scatter="transmission_scatter"),
        **node.named(transmission_scatter_anisotropy="transmission_scatter_anisotropy", subsurface_weight="subsurface", subsurface_color="subsurface_color"),
        **node.named(subsurface_radius_scale="subsurface_radius", subsurface_scatter_anisotropy="subsurface_anisotropy", fuzz_weight="sheen", fuzz_color="sheen_color"),
        **node.named(coat_weight="coat", coat_color="coat_color", coat_ior="coat_IOR", emission_luminance="emission", emission_color="emission_color"),
        **node.named(geometry_thin_walled="thin_walled", geometry_normal="normal", geometry_coat_normal="coat_normal"),
        "specular_weight": terms["specular"] if metal != 1.0 else 1.0,
        "specular_color": edge,
        "specular_roughness": product(terms["specular_roughness"], stretch_gain(stretch)),
        "specular_roughness_anisotropy": stretch,
        "transmission_depth": scene.distance(node.inputs["transmission_depth"], scene.meters_per_unit),
        **_dispersed(terms["transmission_dispersion"], 1.0),
        "subsurface_radius": scene.distance(node.inputs["subsurface_scale"], scene.meters_per_unit),
        "fuzz_roughness": arithmetic("POWER", terms["sheen_roughness"], 0.4),
        "coat_roughness": product(terms["coat_roughness"], stretch_gain(coat_stretch)),
        "coat_roughness_anisotropy": coat_stretch,
        "coat_darkening": 0.0,
        **_filmed(node, "thin_film_thickness", "thin_film_IOR"),
        "geometry_opacity": red if red == green == blue else product(arithmetic("ADD", arithmetic("ADD", red, green), blue), 1.0 / 3.0),
        "geometry_tangent": _turned(terms["tangent"], product(terms["specular_rotation"], -tau), terms["normal"]),
        "geometry_coat_tangent": _turned(terms["tangent"], product(terms["coat_rotation"], -tau), terms["coat_normal"]),
    }


def _gltf(node: ReadNode, /) -> Terms:
    """Reads the glTF metallic-roughness material with its extensions."""
    terms, metal, solid = node.terms, node.terms["metallic"] == 1.0, node.terms["thickness"] != 0.0
    reach, sheen, dark = node.inputs.get("attenuation_distance") if solid else None, node.inputs["sheen_color"].numbers, terms["emissive"] == _BLACK
    if terms["occlusion"] != 1.0:
        node.told("its occlusion", _SHADED)
    if terms["sheen_color"] != _BLACK:
        node.told("its sheen", _FIBERS)
    if reach is not None and terms["transmission"] != 0.0 and terms["base_color"] != _WHITE:
        node.told("the tint of its surface", "OpenPBR colors a solid body by its depth alone")
    square, share = (product(terms[name], terms[name]) for name in ("roughness", "anisotropy_strength"))
    along = arithmetic("ADD", square, product(arithmetic("SUBTRACT", 1.0, square), share))
    width = arithmetic("POWER", product(arithmetic("ADD", product(along, along), product(square, square)), 0.5), 0.25)
    fuzz = 1.0 if sheen is None else float(sheen[:3].max())
    return {
        **node.named(base_color="base_color", base_metalness="metallic", specular_ior="ior", transmission_weight="transmission"),
        **node.named(transmission_color="base_color" if reach is None else "attenuation_color", coat_weight="clearcoat", coat_roughness="clearcoat_roughness"),
        **node.named(thin_film_weight="iridescence", thin_film_ior="iridescence_ior", geometry_normal="normal", geometry_coat_normal="clearcoat_normal"),
        **_COAT,
        "specular_weight": 1.0 if metal else terms["specular"],
        "specular_color": _WHITE if metal else terms["specular_color"],
        "specular_roughness": terms["roughness"] if share == 0.0 else width,
        "specular_roughness_anisotropy": 0.0 if share == 0.0 else arithmetic("SUBTRACT", 1.0, arithmetic("DIVIDE", square, along)),
        **({} if reach is None else {"transmission_depth": node.scene.distance(reach, node.scene.meters_per_unit, "meter")}),
        **_dispersed(terms.get("dispersion", 0.0), 20.0),
        "fuzz_weight": fuzz,
        "fuzz_color": terms["sheen_color"] if sheen is None else (*(sheen[:3] / fuzz).tolist(), 1.0) if fuzz > 0.0 else _WHITE,
        "fuzz_roughness": arithmetic("POWER", terms["sheen_roughness"], 0.4),
        "thin_film_thickness": node.scene.distance(node.inputs["iridescence_thickness"], length_units()["micron"], "nanometer"),
        "emission_luminance": 0.0 if dark else terms["emissive_strength"],
        "emission_color": _WHITE if dark else terms["emissive"],
        "geometry_opacity": {0: 1.0, 1: _cut(terms["alpha"], terms["alpha_cutoff"])}.get(terms["alpha_mode"], terms["alpha"]),
        "geometry_thin_walled": not solid and terms["transmission"] != 0.0,
        "geometry_tangent": _turned(terms["tangent"], terms["anisotropy_rotation"], terms["normal"]),
    }


def _preview(node: ReadNode, /) -> Terms:
    """Reads the USD Preview Surface."""
    terms, threshold, opacity, normal = node.terms, *(node.terms[name] for name in ("opacityThreshold", "opacity", "normal"))
    if terms["occlusion"] != 1.0:
        node.told("its occlusion", _SHADED)
    if terms["displacement"] != 0.0:
        node.told("its height", "Blender moves a surface from the displacement output of a material")
    if opacity != 1.0 and threshold == 0.0 and terms.get("opacityMode", 0) == 0:
        node.told("what its clear parts reflect", "Light passes beside the whole surface here, its highlight included")
    return {
        **(node.named(base_color="diffuseColor", base_metalness="metallic", specular_ior="ior") if terms["useSpecularWorkflow"] == 0 else _by_reflectance(node)),
        **node.named(specular_roughness="roughness", coat_weight="clearcoat", coat_roughness="clearcoatRoughness", emission_color="emissiveColor"),
        **_COAT,
        "emission_luminance": 0.0 if terms["emissiveColor"] == _BLACK else 1.0,
        "geometry_opacity": opacity if threshold == 0.0 else _cut(opacity, threshold),
        "geometry_normal": None if normal == (0.0, 0.0, 1.0) else tangent_normal(normal, signed=True),
    }


def _disney(node: ReadNode, /) -> Terms:
    """Reads Disney's Principled model."""
    terms, stretch = node.terms, node.terms["anisotropic"]
    if terms["sheen"] != 0.0:
        node.told("its sheen", _FIBERS)
    return {
        **node.named(base_color="baseColor", base_metalness="metallic", transmission_weight="specTrans", transmission_color="baseColor", subsurface_weight="subsurface"),
        **node.named(subsurface_color="baseColor", subsurface_radius_scale="subsurfaceDistance", fuzz_weight="sheen", coat_weight="clearcoat"),
        **_COAT,
        "specular_color": _toward(node, "specularTint"),
        "specular_roughness": product(terms["roughness"], stretch_gain(stretch)),
        "specular_roughness_anisotropy": stretch,
        "specular_ior": index_of_refraction(product(terms["specular"], 0.08)) if terms["specTrans"] == 0.0 else terms["ior"],
        "subsurface_radius": 1.0,
        "fuzz_color": _toward(node, "sheenTint"),
        "coat_roughness": arithmetic("SUBTRACT", 1.0, terms["clearcoatGloss"]),
    }


# --- [LOBES]


def _diffuse(node: ReadNode, /) -> Terms:
    """Reads light a surface scatters where it falls."""
    return {**node.named(base_color="color", base_diffuse_roughness="roughness", geometry_normal="normal"), "specular_weight": 0.0}


def _translucent(node: ReadNode, /) -> Terms:
    """Reads light a sheet scatters on its other side."""
    return {**node.named(subsurface_color="color", geometry_normal="normal"), "specular_weight": 0.0, "subsurface_weight": 1.0, "geometry_thin_walled": 1.0}


def _subsurface(node: ReadNode, /) -> Terms:
    """Reads light that enters and leaves elsewhere."""
    return {
        **node.named(subsurface_color="color", subsurface_scatter_anisotropy="anisotropy", geometry_normal="normal"),
        "specular_weight": 0.0,
        "subsurface_weight": 1.0,
        "subsurface_radius": node.scene.distance(PortValue(1.0, unit=node.inputs["radius"].unit), node.scene.meters_per_unit),
        "subsurface_radius_scale": broadcast(node.terms["radius"], bpy.types.NodeSocketVector),
    }


def _sheen(node: ReadNode, /) -> Terms:
    """Reads the fibers over a surface, with nothing below them."""
    if node.terms["mode"] != "zeltner":
        node.told("its look", _FIBERS)
    return {**node.named(fuzz_color="color", fuzz_roughness="roughness", geometry_normal="normal"), "base_weight": 0.0, "specular_weight": 0.0, "fuzz_weight": 1.0}


def _dielectric(node: ReadNode, /) -> Terms:
    """Reads what a clear surface reflects, what it lets through, or both."""
    return _clear(node, node.terms["tint"], node.terms["ior"])


def _conductor(node: ReadNode, /) -> Terms:
    """Reads a metal of a measured index."""
    facing, edge = conductor_colors(node.terms["ior"], node.terms["extinction"])
    return {"base_metalness": 1.0, "base_color": facing, "specular_color": edge, **_highlight(node)}


def _schlick(node: ReadNode, /) -> Terms:
    """Reads a metal by its color facing you and near its edge, or a clear body of that reflectance."""
    if node.terms["scatter_mode"] != "R":
        node.told("its reflectance", "Blender's glass takes an index of refraction")
        return _clear(node, _WHITE, index_of_refraction(node.inputs["color0"].channel(0)))
    if node.terms["color90"] != _WHITE or node.terms["exponent"] != 5.0:
        node.told("how it brightens toward the edge", "Blender takes the color facing you and near the edge, and white at the edge itself")
    return {"base_metalness": 1.0, **node.named(base_color="color0", specular_color="color82"), **_highlight(node)}


def _clear(node: ReadNode, tint: Input, index: Input, /) -> Terms:
    mode = str(node.terms["scatter_mode"])
    body = {"transmission_weight": 1.0, "transmission_color": tint} if "T" in mode else {"base_weight": 0.0}
    return {**body, "specular_weight": float("R" in mode), "specular_color": tint, "specular_ior": index, **_highlight(node)}


def _highlight(node: ReadNode, /) -> Terms:
    """Reads the widths, the direction and the film of a highlight."""
    x, y = map(node.inputs["roughness"].channel, range(2))
    even = x is y or x == y
    stretch = 0.0 if even else arithmetic("SUBTRACT", 1.0, arithmetic("DIVIDE", arithmetic("MINIMUM", x, y), arithmetic("MAXIMUM", x, y)))
    crossed = isinstance(x, int | float) and isinstance(y, int | float) and y > x
    return {
        "specular_roughness": product(arithmetic("SQRT", x) if even else arithmetic("POWER", product(x, y), 0.25), stretch_gain(stretch)),
        "specular_roughness_anisotropy": stretch,
        "geometry_tangent": frame_axis("bitangent") if crossed else node.terms["tangent"],
        "geometry_normal": node.terms["normal"],
        **_filmed(node, "thinfilm_thickness", "thinfilm_ior"),
    }


# --- [SHADING]


def _turned(tangent: Input, turn: Input, normal: Input, /) -> Input:
    """Turns a tangent counterclockwise about the normal."""
    if turn == 0.0:
        return tangent
    return vector_rotate(value_or(tangent, frame_axis("tangent")), turn, value_or(normal, geometry_normal()))


def _cut(opacity: Input, threshold: Input, /) -> Input:
    """Covers a surface whole wherever its opacity reaches a threshold."""
    return arithmetic("SUBTRACT", 1.0, arithmetic("LESS_THAN", opacity, threshold))


def _filmed(node: ReadNode, thickness: str, ior: str, /) -> Terms:
    """Reads a film that is there wherever its thickness is above zero."""
    held = node.scene.distance(node.inputs[thickness], length_units()["micron"], "nanometer")
    return {"thin_film_weight": float(held > 0.0) if isinstance(held, int | float) else 1.0, "thin_film_thickness": held, "thin_film_ior": node.terms[ior]}


def _dispersed(amount: Input, scale: float, /) -> Terms:
    """Reads dispersion, an Abbe number or 20 over one, zero for none."""
    if amount == 0.0:
        return {}
    return {"transmission_dispersion_scale": 1.0, "transmission_dispersion_abbe_number": amount if scale == 1.0 else arithmetic("DIVIDE", scale, amount)}


def _by_reflectance(node: ReadNode, /) -> Terms:
    """Tells a metal from a dielectric by how much it reflects, or keeps a linked reflectance as a tint."""
    diffuse, reflectance = node.terms["diffuseColor"], node.terms["specularColor"]
    kd, ks = (node.inputs[name].numbers for name in ("diffuseColor", "specularColor"))
    if kd is None or ks is None:
        node.told("its reflectance", "OpenPBR reflects by an index of refraction and a tint")
        return {"base_color": diffuse, "specular_color": vector_math("SCALE", reflectance, 1.0 / 0.04) if isinstance(reflectance, Expr) else reflectance}
    kd, ks = kd[:3], ks[:3]
    strongest = float(ks.max())
    if strongest <= 0.08 or (kd.max() > 0.0 and strongest <= 0.17):
        tint = ks / strongest if strongest > 0.0 else numpy.ones(3)
        return {"base_color": diffuse, "specular_ior": index_of_refraction(strongest), "specular_color": (*tint.tolist(), 1.0)}
    dull = 0.04
    slope = float(kd[ks.argmax()]) * (1.0 - strongest) / (1.0 - dull) + strongest - 2.0 * dull
    metal = float(numpy.clip((-slope + (slope**2 - 4.0 * dull * (dull - strongest)) ** 0.5) / (2.0 * dull), 0.0, 1.0))
    metallic = (ks - dull * (1.0 - metal)) / max(metal, 1e-4)
    color = kd * (1.0 - strongest) / ((1.0 - dull) * max(1.0 - metal, 1e-4)) if metal < 1.0 else metallic
    base = numpy.clip(color * (1.0 - metal**2) + metallic * metal**2, 0.0, 1.0)
    return {"base_color": (*base.tolist(), 1.0), "base_metalness": metal, "specular_ior": 1.5}


def _gulbrandsen(facing: NDArray[numpy.float64], edge: NDArray[numpy.float64], /) -> Input:
    """Tint OpenPBR gives the edge of a metal whose index Gulbrandsen's reflectance and edge color state."""
    r, g = numpy.clip(facing, 1e-4, 0.99), numpy.clip(edge, 0.0, 1.0)
    root = numpy.sqrt(r)
    n = g * (1.0 - r) / (1.0 + r) + (1.0 - g) * (1.0 + root) / (1.0 - root)
    k = numpy.sqrt(numpy.maximum((r * (n + 1.0) ** 2 - (n - 1.0) ** 2) / (1.0 - r), 0.0))
    return conductor_colors(tuple(n.tolist()), tuple(k.tolist()))[1]


def index_of_refraction(reflectance: Input, /) -> Input:
    """Index of refraction that reflects a share of the light head-on."""
    root = arithmetic("SQRT", reflectance)
    return arithmetic("DIVIDE", arithmetic("ADD", 1.0, root), arithmetic("SUBTRACT", 1.0, root))


def _toward(node: ReadNode, share: str, /) -> Input:
    """Mixes white toward the color of a body."""
    return simplified(mix(node.terms[share], _WHITE, node.terms["baseColor"], socket_type=bpy.types.NodeSocketColor))


# --- [COMPOSITION] ----------------------------------------------------------------------

MODELS: Final[Mapping[str, Callable[[ReadNode], Terms]]] = MappingProxyType({
    OPENPBR: _open_pbr,
    "UsdPreviewSurface": _preview,
    "burley_diffuse_bsdf": _diffuse,
    "conductor_bsdf": _conductor,
    "dielectric_bsdf": _dielectric,
    "disney_principled": _disney,
    "generalized_schlick_bsdf": _schlick,
    "gltf_pbr": _gltf,
    "oren_nayar_diffuse_bsdf": _diffuse,
    "sheen_bsdf": _sheen,
    "standard_surface": _standard,
    "subsurface_bsdf": _subsurface,
    "translucent_bsdf": _translucent,
})
"""Readers by MaterialX category, each answering lengths in Blender units, films in micrometers and light by the scene's white."""

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
