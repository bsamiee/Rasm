"""Restate the surface models and single lobes other programs write as the terms of OpenPBR."""

from collections.abc import Callable, Mapping
from types import MappingProxyType
from typing import Final

import bpy
import numpy
from numpy.typing import NDArray

from rasm.materials.interchange.values import frame_axis, Inputs, PortValue, Scene, Widths
from rasm.materials.surfaces.closures import conductor_colors, edge_tint, stretch_gain
from rasm.materials.surfaces.inputs import arithmetic, product
from rasm.materials.surfaces.normals import tangent_normal
from rasm.nodes.expressions.values import broadcast, Expr, Input, mix, vector_math, vector_rotate
from rasm.textures.materialx.documents import length_units
from rasm.textures.materialx.surfaces import OPENPBR, OPENPBR_LENGTHS

# --- [TYPES] ----------------------------------------------------------------------------

type Told = Callable[[str, str], None]
type Terms = dict[str, Input]

# --- [VALUES] ---------------------------------------------------------------------------

_WHITE: Final = (1.0, 1.0, 1.0, 1.0)

# --- [OPERATIONS] -----------------------------------------------------------------------


def _open_pbr(scene: Scene, inputs: Inputs, _told: Told, /) -> Terms:
    """Reads OpenPBR itself, its lengths in Blender units, its film in micrometers and its light by the scene's white."""
    micron = length_units()["micron"]

    def restated(name: str, /) -> Input:
        held = inputs[name]
        match OPENPBR_LENGTHS.get(name):
            case "micron":
                return scene.distance(held, micron, "micron")
            case str(unit):
                return scene.distance(held, scene.meters_per_unit, unit)
            case _ if name == "emission_luminance":
                return product(held.term, 1.0 / scene.white_luminance)
            case _:
                return held.term

    return {name: restated(name) for name in inputs}


def _standard(scene: Scene, inputs: Inputs, told: Told, /) -> Terms:
    """Reads Autodesk Standard Surface."""
    terms = {name: held.term for name, held in inputs.items()}
    metal, stretch, coat_stretch, opacity = terms["metalness"], terms["specular_anisotropy"], terms["coat_anisotropy"], inputs["opacity"]
    for name, cause in (
        ("transmission_extra_roughness", "OpenPBR has one roughness for what is reflected and what passes"),
        ("coat_affect_color", "OpenPBR darkens below a coat by the coat's own index"),
        ("coat_affect_roughness", "OpenPBR spreads the highlight below a coat by the coat's own roughness"),
    ):
        if terms[name] != 0.0:
            told(name.replace("_", " "), cause)
    if terms["sheen"] != 0.0:
        told("its sheen", "OpenPBR has another fiber model, matched by eye")
    lanes = tuple(map(opacity.channel, range(3)))
    if not isinstance(opacity.term, tuple) or len(set(lanes)) > 1:
        told("the color of its opacity", "OpenPBR covers every color alike")
    edge, dielectric = terms["specular_color"], metal == 0.0
    if metal == 1.0 and isinstance(terms["base_color"], tuple) and isinstance(edge, tuple):
        edge = _gulbrandsen(numpy.multiply(terms["base_color"][:3], terms["base"]) if isinstance(terms["base"], int | float) else numpy.asarray(terms["base_color"][:3]), numpy.asarray(edge[:3]))
    elif not dielectric and edge != _WHITE:
        told("the edge color of its metal", "One color tints the highlight of the metal and of what is beside it")
    normal = terms["normal"]
    return {
        "base_weight": terms["base"],
        "base_color": terms["base_color"],
        "base_diffuse_roughness": terms["diffuse_roughness"],
        "base_metalness": metal,
        "specular_weight": terms["specular"] if metal != 1.0 else 1.0,
        "specular_color": edge,
        "specular_roughness": product(terms["specular_roughness"], stretch_gain(stretch)),
        "specular_roughness_anisotropy": stretch,
        "specular_ior": terms["specular_IOR"],
        "transmission_weight": terms["transmission"],
        "transmission_color": terms["transmission_color"],
        "transmission_depth": scene.distance(inputs["transmission_depth"], scene.meters_per_unit),
        "transmission_scatter": terms["transmission_scatter"],
        "transmission_scatter_anisotropy": terms["transmission_scatter_anisotropy"],
        **_dispersed(terms["transmission_dispersion"], 1.0),
        "subsurface_weight": terms["subsurface"],
        "subsurface_color": terms["subsurface_color"],
        "subsurface_radius": scene.distance(inputs["subsurface_scale"], scene.meters_per_unit),
        "subsurface_radius_scale": terms["subsurface_radius"],
        "subsurface_scatter_anisotropy": terms["subsurface_anisotropy"],
        "fuzz_weight": terms["sheen"],
        "fuzz_color": terms["sheen_color"],
        "fuzz_roughness": arithmetic("POWER", terms["sheen_roughness"], 0.4),
        "coat_weight": terms["coat"],
        "coat_color": terms["coat_color"],
        "coat_roughness": product(terms["coat_roughness"], stretch_gain(coat_stretch)),
        "coat_roughness_anisotropy": coat_stretch,
        "coat_ior": terms["coat_IOR"],
        "coat_darkening": 0.0,
        **_filmed(scene, inputs, "thin_film_thickness", "thin_film_IOR"),
        "emission_luminance": terms["emission"],
        "emission_color": terms["emission_color"],
        "geometry_opacity": product(arithmetic("ADD", arithmetic("ADD", lanes[0], lanes[1]), lanes[2]), 1.0 / 3.0) if len(set(lanes)) > 1 else lanes[0],
        "geometry_thin_walled": terms["thin_walled"],
        "geometry_normal": normal,
        "geometry_tangent": _turned(terms["tangent"], product(terms["specular_rotation"], -2.0 * numpy.pi), normal),
        "geometry_coat_normal": terms["coat_normal"],
        "geometry_coat_tangent": _turned(terms["tangent"], product(terms["coat_rotation"], -2.0 * numpy.pi), terms["coat_normal"]),
    }


def _gltf(scene: Scene, inputs: Inputs, told: Told, /) -> Terms:
    """Reads the glTF metallic-roughness material with its extensions."""
    terms = {name: held.term for name, held in inputs.items()}
    roughness, strength, thickness, sheen = (terms[name] for name in ("roughness", "anisotropy_strength", "thickness", "sheen_color"))
    if terms["occlusion"] != 1.0:
        told("its occlusion", "Blender finds what is hidden from the light")
    if sheen != (0.0, 0.0, 0.0, 1.0):
        told("its sheen", "OpenPBR has another fiber model, matched by eye")
    square = product(roughness, roughness)
    if strength == 0.0:
        width, stretch = roughness, 0.0
    else:
        share = product(strength, strength)
        along = arithmetic("ADD", square, product(arithmetic("SUBTRACT", 1.0, square), share))
        width = arithmetic("POWER", product(arithmetic("ADD", product(along, along), product(square, square)), 0.5), 0.25)
        stretch = arithmetic("SUBTRACT", 1.0, arithmetic("DIVIDE", square, along))
    alpha = terms["alpha"]
    covered = 1.0 if terms["alpha_mode"] == 0 else arithmetic("SUBTRACT", 1.0, arithmetic("LESS_THAN", alpha, terms["alpha_cutoff"])) if terms["alpha_mode"] == 1 else alpha
    solid, reach = thickness != 0.0, terms.get("attenuation_distance")
    if solid and terms["transmission"] != 0.0 and terms["base_color"] != _WHITE and reach is not None:
        told("the tint of its surface", "OpenPBR colors a solid body by its depth alone")
    inside = (
        {"transmission_color": terms["attenuation_color"], "transmission_depth": scene.distance(inputs["attenuation_distance"], scene.meters_per_unit, "meter")}
        if solid and reach is not None
        else {"transmission_color": terms["base_color"]}
    )
    fuzz, fiber = (max(sheen[:3]), sheen) if isinstance(sheen, tuple) else (1.0, sheen)
    return {
        "base_color": terms["base_color"],
        "base_metalness": terms["metallic"],
        "specular_weight": terms["specular"] if terms["metallic"] != 1.0 else 1.0,
        "specular_color": terms["specular_color"] if terms["metallic"] != 1.0 else _WHITE,
        "specular_roughness": width,
        "specular_roughness_anisotropy": stretch,
        "specular_ior": terms["ior"],
        "transmission_weight": terms["transmission"],
        **inside,
        **(_dispersed(terms["dispersion"], 20.0) if "dispersion" in terms else {}),
        "coat_weight": terms["clearcoat"],
        "coat_roughness": terms["clearcoat_roughness"],
        "coat_ior": 1.5,
        "coat_darkening": 0.0,
        "fuzz_weight": fuzz,
        "fuzz_color": (*(lane / fuzz for lane in fiber[:3]), 1.0) if isinstance(fiber, tuple) and fuzz > 0.0 else fiber if isinstance(fiber, Expr) else _WHITE,
        "fuzz_roughness": arithmetic("POWER", terms["sheen_roughness"], 0.4),
        "thin_film_weight": terms["iridescence"],
        "thin_film_thickness": scene.distance(inputs["iridescence_thickness"], length_units()["micron"], "nanometer"),
        "thin_film_ior": terms["iridescence_ior"],
        "emission_luminance": terms["emissive_strength"] if terms["emissive"] != (0.0, 0.0, 0.0, 1.0) else 0.0,
        "emission_color": terms["emissive"] if terms["emissive"] != (0.0, 0.0, 0.0, 1.0) else _WHITE,
        "geometry_opacity": covered,
        "geometry_thin_walled": not solid and terms["transmission"] != 0.0,
        "geometry_normal": terms["normal"],
        "geometry_tangent": _turned(terms["tangent"], terms["anisotropy_rotation"], terms["normal"]),
        "geometry_coat_normal": terms["clearcoat_normal"],
    }


def _preview(_scene: Scene, inputs: Inputs, told: Told, /) -> Terms:
    """Reads the USD Preview Surface."""
    terms = {name: held.term for name, held in inputs.items()}
    if terms["occlusion"] != 1.0:
        told("its occlusion", "Blender finds what is hidden from the light")
    if terms["displacement"] != 0.0:
        told("its height", "Blender moves a surface from the displacement output of a material")
    if terms["opacity"] != 1.0 and terms["opacityThreshold"] == 0.0 and terms.get("opacityMode", 0) == 0:
        told("what its clear parts reflect", "Light passes beside the whole surface here, its highlight included")
    threshold, opacity, normal = terms["opacityThreshold"], terms["opacity"], terms["normal"]
    covered = opacity if threshold == 0.0 else arithmetic("SUBTRACT", 1.0, arithmetic("LESS_THAN", opacity, threshold))
    body = (
        _by_reflectance(terms["diffuseColor"], terms["specularColor"], told)
        if terms["useSpecularWorkflow"]
        else {"base_color": terms["diffuseColor"], "base_metalness": terms["metallic"], "specular_ior": terms["ior"]}
    )
    return {
        **body,
        "specular_roughness": terms["roughness"],
        "coat_weight": terms["clearcoat"],
        "coat_roughness": terms["clearcoatRoughness"],
        "coat_ior": 1.5,
        "coat_darkening": 0.0,
        "emission_luminance": 0.0 if terms["emissiveColor"] == (0.0, 0.0, 0.0, 1.0) else 1.0,
        "emission_color": terms["emissiveColor"],
        "geometry_opacity": covered,
        "geometry_normal": None if normal == (0.0, 0.0, 1.0) else tangent_normal(normal, signed=True),
    }


def _disney(_scene: Scene, inputs: Inputs, told: Told, /) -> Terms:
    """Reads Disney's Principled model."""
    terms = {name: held.term for name, held in inputs.items()}
    if terms["sheen"] != 0.0:
        told("its sheen", "OpenPBR has another fiber model, matched by eye")
    color, stretch = terms["baseColor"], terms["anisotropic"]
    return {
        "base_color": color,
        "base_metalness": terms["metallic"],
        "specular_color": _toward(color, terms["specularTint"]),
        "specular_roughness": product(terms["roughness"], stretch_gain(stretch)),
        "specular_roughness_anisotropy": stretch,
        "specular_ior": index_of_refraction(product(terms["specular"], 0.08)) if terms["specTrans"] == 0.0 else terms["ior"],
        "transmission_weight": terms["specTrans"],
        "transmission_color": color,
        "subsurface_weight": terms["subsurface"],
        "subsurface_color": color,
        "subsurface_radius": 1.0,
        "subsurface_radius_scale": terms["subsurfaceDistance"],
        "fuzz_weight": terms["sheen"],
        "fuzz_color": _toward(color, terms["sheenTint"]),
        "coat_weight": terms["clearcoat"],
        "coat_roughness": arithmetic("SUBTRACT", 1.0, terms["clearcoatGloss"]),
        "coat_ior": 1.5,
        "coat_darkening": 0.0,
    }


# --- [LOBES]


def _diffuse(_scene: Scene, inputs: Inputs, _told: Told, /) -> Terms:
    """Reads light a surface scatters where it falls."""
    return {"base_color": inputs["color"].term, "base_diffuse_roughness": inputs["roughness"].term, "specular_weight": 0.0, "geometry_normal": inputs["normal"].term}


def _translucent(_scene: Scene, inputs: Inputs, _told: Told, /) -> Terms:
    """Reads light a sheet scatters on its other side."""
    return {"specular_weight": 0.0, "subsurface_weight": 1.0, "subsurface_color": inputs["color"].term, "geometry_thin_walled": 1.0, "geometry_normal": inputs["normal"].term}


def _subsurface(scene: Scene, inputs: Inputs, _told: Told, /) -> Terms:
    """Reads light that enters and leaves elsewhere."""
    return {
        "specular_weight": 0.0,
        "subsurface_weight": 1.0,
        "subsurface_color": inputs["color"].term,
        "subsurface_radius": scene.distance(PortValue(1.0, unit=inputs["radius"].unit), scene.meters_per_unit),
        "subsurface_radius_scale": broadcast(inputs["radius"].term, bpy.types.NodeSocketVector),
        "subsurface_scatter_anisotropy": inputs["anisotropy"].term,
        "geometry_normal": inputs["normal"].term,
    }


def _sheen(_scene: Scene, inputs: Inputs, told: Told, /) -> Terms:
    """Reads the fibers over a surface, with nothing below them."""
    if inputs["mode"].term != "zeltner":
        told("its look", "OpenPBR has another fiber model, matched by eye")
    return {"base_weight": 0.0, "specular_weight": 0.0, "fuzz_weight": 1.0, "fuzz_color": inputs["color"].term, "fuzz_roughness": inputs["roughness"].term, "geometry_normal": inputs["normal"].term}


def _dielectric(scene: Scene, inputs: Inputs, _told: Told, /) -> Terms:
    """Reads what a clear surface reflects, what it lets through, or both."""
    return _clear(scene, inputs, inputs["tint"].term, inputs["ior"].term)


def _conductor(scene: Scene, inputs: Inputs, _told: Told, /) -> Terms:
    """Reads a metal of a measured index."""
    facing, edge = conductor_colors(inputs["ior"].term, inputs["extinction"].term)
    return {"base_metalness": 1.0, "base_color": facing, "specular_color": edge, **_highlight(scene, inputs)}


def _schlick(scene: Scene, inputs: Inputs, told: Told, /) -> Terms:
    """Reads a metal by its color facing you and near its edge, or a clear body of that reflectance."""
    if inputs["scatter_mode"].term != "R":
        told("its reflectance", "Blender's glass takes an index of refraction")
        return _clear(scene, inputs, _WHITE, index_of_refraction(inputs["color0"].channel(0)))
    if inputs["color90"].term != _WHITE or inputs["exponent"].term != 5.0:
        told("how it brightens toward the edge", "Blender takes the color facing you and near the edge, and white at the edge itself")
    return {"base_metalness": 1.0, "base_color": inputs["color0"].term, "specular_color": inputs["color82"].term, **_highlight(scene, inputs)}


def _clear(scene: Scene, inputs: Inputs, tint: Input, index: Input, /) -> Terms:
    mode = str(inputs["scatter_mode"].term)
    body = {"transmission_weight": 1.0, "transmission_color": tint} if "T" in mode else {"base_weight": 0.0}
    return {**body, "specular_weight": float("R" in mode), "specular_color": tint, "specular_ior": index, **_highlight(scene, inputs)}


def _highlight(scene: Scene, inputs: Inputs, /) -> Terms:
    """Reads the widths, the direction and the film of a highlight."""
    match inputs["roughness"].value:
        case Widths(roughness, stretch):
            across = False
        case _:
            x, y = map(inputs["roughness"].channel, range(2))
            roughness, wide = arithmetic("POWER", product(x, y), 0.25), arithmetic("MAXIMUM", x, y)
            stretch = 0.0 if x == y else arithmetic("SUBTRACT", 1.0, arithmetic("DIVIDE", arithmetic("MINIMUM", x, y), wide))
            across = isinstance(x, int | float) and isinstance(y, int | float) and y > x
    return {
        "specular_roughness": product(roughness, stretch_gain(stretch)),
        "specular_roughness_anisotropy": stretch,
        "geometry_tangent": frame_axis("bitangent") if across else inputs["tangent"].term,
        "geometry_normal": inputs["normal"].term,
        **_filmed(scene, inputs, "thinfilm_thickness", "thinfilm_ior"),
    }


# --- [SHADING]


def _turned(tangent: Input, turn: Input, normal: Input, /) -> Input:
    """Turns a tangent counterclockwise about the normal."""
    if turn == 0.0:
        return tangent
    return vector_rotate(frame_axis("tangent") if tangent is None else tangent, turn, frame_axis("normal") if normal is None else normal)


def _filmed(scene: Scene, inputs: Inputs, thickness: str, ior: str, /) -> Terms:
    """Reads a film that is there wherever its thickness is above zero."""
    held = scene.distance(inputs[thickness], length_units()["micron"], "nanometer")
    return {"thin_film_weight": float(held > 0.0) if isinstance(held, int | float) else 1.0, "thin_film_thickness": held, "thin_film_ior": inputs[ior].term}


def _dispersed(amount: Input, scale: float, /) -> Terms:
    """Reads dispersion, an Abbe number or 20 over one, zero for none."""
    if amount == 0.0:
        return {}
    return {"transmission_dispersion_scale": 1.0, "transmission_dispersion_abbe_number": amount if scale == 1.0 else arithmetic("DIVIDE", scale, amount)}


def _by_reflectance(diffuse: Input, reflectance: Input, told: Told, /) -> Terms:
    """Tells a metal from a dielectric by how much it reflects, or keeps a linked reflectance as a tint."""
    if not isinstance(reflectance, tuple) or not isinstance(diffuse, tuple):
        told("its reflectance", "OpenPBR reflects by an index of refraction and a tint")
        return {"base_color": diffuse, "specular_color": vector_math("SCALE", reflectance, 1.0 / 0.04) if isinstance(reflectance, Expr) else reflectance}
    kd, ks = (numpy.asarray(term[:3], dtype=numpy.float64) for term in (diffuse, reflectance))
    strongest = float(ks.max())
    if strongest <= 0.08 or (kd.max() > 0.0 and strongest <= 0.17):
        tint = ks / strongest if strongest > 0.0 else numpy.ones(3)
        return {"base_color": diffuse, "specular_ior": index_of_refraction(strongest), "specular_color": (*map(float, tint), 1.0)}
    dull = 0.04
    slope = float(kd[ks.argmax()]) * (1.0 - strongest) / (1.0 - dull) + strongest - 2.0 * dull
    metal = float(numpy.clip((-slope + (slope**2 - 4.0 * dull * (dull - strongest)) ** 0.5) / (2.0 * dull), 0.0, 1.0))
    metallic = (ks - dull * (1.0 - metal)) / max(metal, 1e-4)
    color = kd * (1.0 - strongest) / ((1.0 - dull) * max(1.0 - metal, 1e-4)) if metal < 1.0 else metallic
    base = numpy.clip(color * (1.0 - metal**2) + metallic * metal**2, 0.0, 1.0)
    return {"base_color": (*map(float, base), 1.0), "base_metalness": metal, "specular_ior": 1.5}


def _gulbrandsen(facing: NDArray[numpy.float64], edge: NDArray[numpy.float64], /) -> Input:
    """Tint OpenPBR gives the edge of a metal whose index Gulbrandsen's reflectance and edge color state."""
    r, g = numpy.clip(facing, 1e-4, 0.99), numpy.clip(edge, 0.0, 1.0)
    root = numpy.sqrt(r)
    n = g * (1.0 - r) / (1.0 + r) + (1.0 - g) * (1.0 + root) / (1.0 - root)
    return edge_tint(n, numpy.sqrt(numpy.maximum((r * (n + 1.0) ** 2 - (n - 1.0) ** 2) / (1.0 - r), 0.0)))


def index_of_refraction(reflectance: Input, /) -> Input:
    """Index of refraction that reflects a share of the light head-on."""
    root = arithmetic("SQRT", reflectance)
    return arithmetic("DIVIDE", arithmetic("ADD", 1.0, root), arithmetic("SUBTRACT", 1.0, root))


def _toward(color: Input, share: Input, /) -> Input:
    """Mixes white toward a color."""
    match color, share:
        case (_, 0.0) | (1.0, 1.0, 1.0, 1.0), _:
            return _WHITE
        case tuple(), int() | float():
            return (*(1.0 + (lane - 1.0) * share for lane in color[:3]), 1.0)
        case _:
            return mix(share, _WHITE, color, socket_type=bpy.types.NodeSocketColor)


# --- [COMPOSITION] ----------------------------------------------------------------------

MODELS: Final[Mapping[str, Callable[[Scene, Inputs, Told], Terms]]] = MappingProxyType({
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
