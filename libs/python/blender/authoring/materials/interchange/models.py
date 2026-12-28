"""Restate the complete surface models other programs write as the terms of Blender's OpenPBR node."""

from collections.abc import Callable, Mapping
from types import MappingProxyType
from typing import Final

import bpy
import numpy
from numpy.typing import NDArray

from rasm.materials.interchange.values import frame_axis, Inputs, Scene
from rasm.materials.surfaces.closures import stretch_gain
from rasm.materials.surfaces.inputs import arithmetic, product
from rasm.materials.surfaces.normals import tangent_normal
from rasm.nodes.expressions.values import Expr, Input, mix, vector_math, vector_rotate
from rasm.textures.materialx.documents import length_units
from rasm.textures.materialx.surfaces import OPENPBR, OPENPBR_LENGTHS

# --- [TYPES] ----------------------------------------------------------------------------

type Told = Callable[[str, str], None]

# --- [VALUES] ---------------------------------------------------------------------------

_WHITE: Final = (1.0, 1.0, 1.0, 1.0)
_OBLIQUE: Final = 1.0 / 7.0
"""Cosine of the angle OpenPBR colors the edge of a metal at."""

# --- [OPERATIONS] -----------------------------------------------------------------------


def _open_pbr(scene: Scene, inputs: Inputs, _told: Told, /) -> dict[str, Input]:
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


def _standard(scene: Scene, inputs: Inputs, told: Told, /) -> dict[str, Input]:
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
        edge = _edge_tint(numpy.multiply(terms["base_color"][:3], terms["base"]) if isinstance(terms["base"], int | float) else numpy.asarray(terms["base_color"][:3]), numpy.asarray(edge[:3]))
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


def _gltf(scene: Scene, inputs: Inputs, told: Told, /) -> dict[str, Input]:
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


def _preview(_scene: Scene, inputs: Inputs, told: Told, /) -> dict[str, Input]:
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


def _disney(_scene: Scene, inputs: Inputs, told: Told, /) -> dict[str, Input]:
    """Reads Disney's Principled model."""
    terms = {name: held.term for name, held in inputs.items()}
    if terms["sheen"] != 0.0:
        told("its sheen", "OpenPBR has another fiber model, matched by eye")
    color, stretch = terms["baseColor"], terms["anisotropic"]
    root = arithmetic("SQRT", product(terms["specular"], 0.08))
    return {
        "base_color": color,
        "base_metalness": terms["metallic"],
        "specular_color": _toward(color, terms["specularTint"]),
        "specular_roughness": product(terms["roughness"], stretch_gain(stretch)),
        "specular_roughness_anisotropy": stretch,
        "specular_ior": arithmetic("DIVIDE", arithmetic("ADD", 1.0, root), arithmetic("SUBTRACT", 1.0, root)) if terms["specTrans"] == 0.0 else terms["ior"],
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


# --- [SHADING]


def _turned(tangent: Input, turn: Input, normal: Input, /) -> Input:
    """Turns a tangent counterclockwise about the normal."""
    if turn == 0.0:
        return tangent
    return vector_rotate(frame_axis("tangent") if tangent is None else tangent, turn, frame_axis("normal") if normal is None else normal)


def _filmed(scene: Scene, inputs: Inputs, thickness: str, ior: str, /) -> dict[str, Input]:
    """Reads a film that is there wherever its thickness is above zero."""
    held = scene.distance(inputs[thickness], length_units()["micron"], "nanometer")
    return {"thin_film_weight": float(held > 0.0) if isinstance(held, int | float) else 1.0, "thin_film_thickness": held, "thin_film_ior": inputs[ior].term}


def _dispersed(amount: Input, scale: float, /) -> dict[str, Input]:
    """Reads dispersion, an Abbe number or 20 over one, zero for none."""
    if amount == 0.0:
        return {}
    return {"transmission_dispersion_scale": 1.0, "transmission_dispersion_abbe_number": amount if scale == 1.0 else arithmetic("DIVIDE", scale, amount)}


def _by_reflectance(diffuse: Input, reflectance: Input, told: Told, /) -> dict[str, Input]:
    """Tells a metal from a dielectric by how much it reflects, or keeps a linked reflectance as a tint."""
    if not isinstance(reflectance, tuple) or not isinstance(diffuse, tuple):
        told("its reflectance", "OpenPBR reflects by an index of refraction and a tint")
        return {"base_color": diffuse, "specular_color": vector_math("SCALE", reflectance, 1.0 / 0.04) if isinstance(reflectance, Expr) else reflectance}
    kd, ks = (numpy.asarray(term[:3], dtype=numpy.float64) for term in (diffuse, reflectance))
    strongest = float(ks.max())
    if strongest <= 0.08 or (kd.max() > 0.0 and strongest <= 0.17):
        root = strongest**0.5
        tint = ks / strongest if strongest > 0.0 else numpy.ones(3)
        return {"base_color": diffuse, "specular_ior": (1.0 + root) / (1.0 - root), "specular_color": (*map(float, tint), 1.0)}
    dull = 0.04
    slope = float(kd[ks.argmax()]) * (1.0 - strongest) / (1.0 - dull) + strongest - 2.0 * dull
    metal = float(numpy.clip((-slope + (slope**2 - 4.0 * dull * (dull - strongest)) ** 0.5) / (2.0 * dull), 0.0, 1.0))
    metallic = (ks - dull * (1.0 - metal)) / max(metal, 1e-4)
    color = kd * (1.0 - strongest) / ((1.0 - dull) * max(1.0 - metal, 1e-4)) if metal < 1.0 else metallic
    base = numpy.clip(color * (1.0 - metal**2) + metallic * metal**2, 0.0, 1.0)
    return {"base_color": (*map(float, base), 1.0), "base_metalness": metal, "specular_ior": 1.5}


def _edge_tint(facing: NDArray[numpy.float64], edge: NDArray[numpy.float64], /) -> tuple[float, ...]:
    """Tint OpenPBR gives the edge of a metal whose index Gulbrandsen's reflectance and edge color state."""
    r, g = numpy.clip(facing, 1e-4, 0.99), numpy.clip(edge, 0.0, 1.0)
    root = numpy.sqrt(r)
    n = g * (1.0 - r) / (1.0 + r) + (1.0 - g) * (1.0 + root) / (1.0 - root)
    k2 = numpy.maximum((r * (n + 1.0) ** 2 - (n - 1.0) ** 2) / (1.0 - r), 0.0)
    cosine, sine2 = _OBLIQUE, 1.0 - _OBLIQUE**2
    held = n**2 - k2 - sine2
    ab = numpy.sqrt(held**2 + 4.0 * n**2 * k2)
    a = numpy.sqrt(numpy.maximum(0.5 * (ab + held), 0.0))
    s = (ab + cosine**2 - 2.0 * a * cosine) / (ab + cosine**2 + 2.0 * a * cosine)
    p = s * (cosine**2 * ab + sine2**2 - 2.0 * a * cosine * sine2) / (cosine**2 * ab + sine2**2 + 2.0 * a * cosine * sine2)
    seen = 0.5 * (s + p)
    return (*map(float, numpy.clip(seen / (r + (1.0 - r) * (1.0 - cosine) ** 5), 0.0, 1.0)), 1.0)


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

MODELS: Final[Mapping[str, Callable[[Scene, Inputs, Told], dict[str, Input]]]] = MappingProxyType({
    OPENPBR: _open_pbr,
    "UsdPreviewSurface": _preview,
    "disney_principled": _disney,
    "gltf_pbr": _gltf,
    "standard_surface": _standard,
})
"""Readers by MaterialX category, each answering lengths in Blender units, films in micrometers and light by the scene's white."""

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
