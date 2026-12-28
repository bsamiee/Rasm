"""One surface from several that share a texel, each stated in the terms of OpenPBR."""

from collections.abc import Mapping
from types import MappingProxyType
from typing import Final

import msgspec
import numpy

from rasm.textures.materials.listing import Plane

# --- [VALUES] ---------------------------------------------------------------------------

LIGHT: Final = frozenset({"emission_color", "emission_luminance"})
TERMS: Final[Mapping[str, tuple[float, ...]]] = MappingProxyType({
    "base_weight": (1.0,),
    "base_color": (0.8, 0.8, 0.8),
    "base_metalness": (0.0,),
    "base_diffuse_roughness": (0.0,),
    "conductor_weight": (1.0,),
    "specular_weight": (1.0,),
    "specular_color": (1.0, 1.0, 1.0),
    "specular_roughness": (0.3,),
    "specular_ior": (1.5,),
    "stretch": (0.0, 0.0),
    "transmission_weight": (0.0,),
    "transmission_color": (1.0, 1.0, 1.0),
    "transmission_depth": (0.0,),
    "transmission_scatter": (0.0, 0.0, 0.0),
    "transmission_scatter_anisotropy": (0.0,),
    "dispersion": (0.0,),
    "subsurface_weight": (0.0,),
    "subsurface_color": (0.8, 0.8, 0.8),
    "subsurface_reach": (1.0, 0.5, 0.25),
    "subsurface_scatter_anisotropy": (0.0,),
    "coat_weight": (0.0,),
    "coat_color": (1.0, 1.0, 1.0),
    "coat_roughness": (0.0,),
    "coat_stretch": (0.0, 0.0),
    "coat_ior": (1.6,),
    "coat_darkening": (1.0,),
    "fuzz_weight": (0.0,),
    "fuzz_color": (1.0, 1.0, 1.0),
    "fuzz_roughness": (0.5,),
    "thin_film_weight": (0.0,),
    "thin_film_thickness": (0.5,),
    "thin_film_ior": (1.4,),
    "emission_luminance": (0.0,),
    "emission_color": (1.0, 1.0, 1.0),
    "geometry_opacity": (1.0,),
    "geometry_thin_walled": (0.0,),
    "geometry_normal": (0.0, 0.0, 1.0),
    "geometry_coat_normal": (0.0, 0.0, 1.0),
})
"""Every term a part can state with its usual value.

They are the inputs of OpenPBR but for five. `stretch` and `coat_stretch` hold the anisotropy of a highlight as
a vector at twice its angle, y up. `subsurface_reach` is the free path of each band, `dispersion` the reciprocal
of the Abbe number, and `conductor_weight` the specular weight of a metal, for a surface that dims it apart.
"""
_TINY: Final = 1e-6

# --- [TYPES] ----------------------------------------------------------------------------


class Part(msgspec.Struct, frozen=True, eq=False):
    """One of the surfaces.

    - `area`: Share of each texel it covers, `(texels, 1)`, or `(1, 1)` where that is the same everywhere
    - `terms`: Lanes of what it states, laid out the same way. One that states light alone gives it off and covers nothing
    """

    area: Plane
    terms: Mapping[str, Plane]


# --- [OPERATIONS] -----------------------------------------------------------------------


def joined(parts: tuple[Part, ...], /) -> dict[str, Plane]:
    """Joins what shares some texels into one surface.

    Parts side by side divide a texel by area, and what none of them covers is black. Parts laid over one
    another add up to more than the texel, so each takes the share of it that its light needs. A metal and
    a body keep a color each, and highlights of unlike width stay two, the wider one as the haze.

    Returns:
        Lanes by listed property, with `transmission_scatter`, `subsurface_reach` and the normals as the terms state them.
    """
    none = numpy.zeros((1, 1), numpy.float32)
    bodies = tuple(part for part in parts if part.terms.keys() - LIGHT) or (Part(none, {"base_weight": none, "specular_weight": none}),)

    def held(name: str, among: tuple[Part, ...] = bodies, /) -> Plane:
        """Lanes of one term, `(parts, texels, lanes)`."""
        return numpy.stack(numpy.broadcast_arrays(*(part.terms.get(name, numpy.array([TERMS[name]], numpy.float32)) for part in among)))

    metal, through, below = (numpy.clip(held(name), 0.0, 1.0) for name in ("base_metalness", "transmission_weight", "subsurface_weight"))
    white, tint, shine, ior = (held(name) for name in ("base_weight", "specular_color", "specular_weight", "specular_ior"))
    base, glass, flesh = (held(name) for name in ("base_color", "transmission_color", "subsurface_color"))
    area, covering, plain = numpy.stack(numpy.broadcast_arrays(*(part.area for part in bodies))), held("geometry_opacity"), 1.0 - metal
    mirrored = metal * white * base * held("conductor_weight") + plain * numpy.clip(shine * ((ior - 1.0) / (ior + 1.0)) ** 2, 0.0, 1.0) * tint
    reflected = mirrored + plain * (through * glass + (1.0 - through) * (below * flesh + (1.0 - below) * white * base))
    solid, clear = area * covering, (area * (1.0 - covering)).sum(axis=0)
    opacity = numpy.clip(numpy.maximum(1.0 - clear, (solid * reflected).sum(axis=0).max(axis=-1, keepdims=True)), 0.0, 1.0)

    whole = solid / numpy.maximum(opacity, _TINY)
    total, light = whole.sum(axis=0), whole * reflected.max(axis=-1, keepdims=True)
    needed = light.sum(axis=0)
    share = numpy.where((total > 1.0 + 1e-3) & (needed > _TINY), light / numpy.maximum(needed, _TINY), whole / numpy.maximum(total, _TINY))
    gain = numpy.where(share > _TINY, whole / numpy.maximum(share, _TINY), 0.0)

    def over(weights: Plane, values: Plane, among: Plane | None = None, /) -> Plane:
        """Mean of values by weight, `among` naming another sum to divide by. Texels where nothing weighs take the mean of the others, so samples between two texels keep their color."""
        divisor, summed = (weights if among is None else among).sum(axis=0), (weights * values).sum(axis=0)
        usual = summed.mean(axis=0) / divisor.mean(axis=0) if divisor.any() else values.mean(axis=(0, 1))
        return numpy.where(divisor > _TINY, summed / numpy.maximum(divisor, _TINY), usual)

    def of(weights: Plane, *names: str) -> dict[str, Plane]:
        return {name: over(weights, held(name)) for name in names}

    ore, clay = share * metal, share * plain
    clearing, opaque = clay * through, clay * (1.0 - through)
    matte, fleshy = opaque * (1.0 - below), opaque * below
    metalness, metallic = ore.sum(axis=0), over(ore * gain, white * base, ore)
    strength, index = over(clay * gain, shine, clay), over(clay * shine if (clay * shine).any() else clay, ior)
    root = numpy.sqrt(numpy.clip(strength * ((index - 1.0) / (index + 1.0)) ** 2, 0.0, 0.8))
    core, broad, haze = _highlights(whole * mirrored, *_moments(held("specular_roughness"), held("stretch")))
    coated, dusted, filmed = (whole * held(name) for name in ("coat_weight", "fuzz_weight", "thin_film_weight"))
    varnish = _mean(coated, *_moments(held("coat_roughness"), held("coat_stretch")))
    given = parts or bodies
    lit = numpy.stack(numpy.broadcast_arrays(*(part.area for part in given))) * held("geometry_opacity", given) * held("emission_luminance", given)
    glow = (lit * held("emission_color", given)).sum(axis=0) / numpy.maximum(opacity, _TINY)
    brightest = glow.max(axis=-1, keepdims=True)

    def shared(weights: Plane, /) -> Plane:
        return numpy.minimum(weights.sum(axis=0), 1.0)

    return {
        "geometry_opacity": opacity,
        "base_color": _beside(numpy.where(opaque.sum(axis=0) > _TINY, over(matte * white, base), metallic), numpy.minimum(over(matte * gain, white, matte), 1.0)),
        "conductor": _beside(numpy.where(metalness > _TINY, metallic, over(share, base)), metalness),
        "edge_tint": over(ore, tint),
        "specular_color": _beside(over(clay * gain * shine, tint), numpy.minimum(strength, 1.0)),
        "specular_ior": numpy.where(strength > 1.0, (1.0 + root) / (1.0 - root), index),
        "specular_roughness": core[0],
        "anisotropy": core[1],
        "haze": haze,
        "haze_roughness": broad[0],
        "haze_anisotropy": broad[1],
        "transmission_color": _beside(numpy.minimum(over(clearing * gain, glass, clearing), 1.0), over(clay, through)),
        "subsurface_color": _beside(numpy.minimum(over(fleshy * gain, flesh, fleshy), 1.0), over(opaque, below)),
        "coat_color": _beside(over(coated, held("coat_color")), shared(coated)),
        "coat_roughness": varnish[0],
        "coat_anisotropy": varnish[1],
        "fuzz_color": _beside(over(dusted, held("fuzz_color")), shared(dusted)),
        "thin_film_weight": shared(filmed),
        "emission_color": _beside(numpy.where(brightest > 0.0, glow / numpy.maximum(brightest, _TINY), 1.0), brightest),
        **of(share, "geometry_normal"),
        **of(ore, "conductor_weight"),
        **of(clay, "geometry_thin_walled"),
        **of(opaque, "base_diffuse_roughness"),
        **of(clearing, "transmission_depth", "transmission_scatter", "transmission_scatter_anisotropy", "dispersion"),
        **of(fleshy, "subsurface_reach", "subsurface_scatter_anisotropy"),
        **of(coated, "coat_ior", "coat_darkening", "geometry_coat_normal"),
        **of(dusted, "fuzz_roughness"),
        **of(filmed, "thin_film_thickness", "thin_film_ior"),
    }


# --- [HIGHLIGHTS]


def _moments(roughness: Plane, stretch: Plane, /) -> tuple[Plane, Plane]:
    """Fourth power of the width a round highlight of the same light has, and the moment of its slopes with y down, both of which add up."""
    amount = numpy.clip(numpy.linalg.norm(stretch, axis=-1, keepdims=True), 0.0, 0.999)
    narrow = (1.0 - amount) ** 2
    strength = (1.0 - narrow) / (1.0 + narrow)
    direction = stretch / numpy.maximum(amount, _TINY) * numpy.array((1.0, -1.0), numpy.float32)
    return numpy.clip(roughness, 0.0, 1.0) ** 4 / numpy.sqrt(1.0 - strength**2), direction * strength


def _mean(weights: Plane, power: Plane, moment: Plane, /) -> tuple[Plane, Plane]:
    """Roughness and moment of highlights seen as one."""
    whole = weights.sum(axis=0)
    mean = numpy.where(whole > _TINY, (weights * power).sum(axis=0) / numpy.maximum(whole, _TINY), power.mean(axis=0))
    leaning = (weights * power * moment).sum(axis=0) / numpy.maximum(whole * mean, _TINY**2)
    return numpy.minimum(mean, 1.0) ** 0.25, numpy.where(whole > _TINY, leaning, 0.0)


def _highlights(light: Plane, power: Plane, moment: Plane, /) -> tuple[tuple[Plane, Plane], tuple[Plane, Plane], Plane]:
    """Divides highlights into a narrow and a wide group where their widths fall apart most, by the light of each band.

    Returns:
        Roughness and moment of both groups, the same where one highlight is all there is to see, and the color and share of the light the wide one takes.
    """
    weight, width = light.mean(axis=-1, keepdims=True), numpy.sqrt(power)
    order = numpy.argsort(numpy.broadcast_to(width, numpy.broadcast_shapes(width.shape, weight.shape)), axis=0)
    rows = order.shape[:2]
    light, weight, power, moment, width = (numpy.take_along_axis(numpy.broadcast_to(held, (*rows, held.shape[-1])), order, axis=0) for held in (light, weight, power, moment, width))
    count, first = (numpy.cumsum(weight * width**degree, axis=0) for degree in (0, 1))
    apart = first**2 / numpy.maximum(count, _TINY) + (first[-1] - first) ** 2 / numpy.maximum(count[-1] - count, _TINY)
    narrow = numpy.arange(len(order))[:, None, None] <= apart.argmax(axis=0)
    one, core, broad = _mean(weight, power, moment), _mean(weight * narrow, power, moment), _mean(weight * ~narrow, power, moment)
    taken = (light * ~narrow).sum(axis=0) / numpy.maximum(light.sum(axis=0), _TINY)
    most = taken.max(axis=-1, keepdims=True)
    single = (broad[0] - core[0] < 0.02) | (most < 1.0 / 256.0) | (taken.min(axis=-1, keepdims=True) > 255.0 / 256.0)
    parted = tuple(tuple(numpy.where(single, whole, part) for whole, part in zip(one, group, strict=True)) for group in (core, broad))
    return parted[0], parted[1], numpy.where(single, numpy.array((1.0, 1.0, 1.0, 0.0), numpy.float32), _beside(taken / numpy.maximum(most, _TINY), most))


def _beside(color: Plane, weight: Plane, /) -> Plane:
    texels = max(len(color), len(weight))
    return numpy.concatenate((numpy.broadcast_to(color, (texels, color.shape[-1])), numpy.broadcast_to(weight, (texels, 1))), axis=-1)


# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
