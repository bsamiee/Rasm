"""One surface from several that share a point, each stated in the terms of OpenPBR, by one set of rules over texels and shader nodes."""

from collections.abc import Callable, Iterable, Mapping
from functools import reduce
from itertools import starmap
from operator import add, mul
from types import MappingProxyType
from typing import Final

import msgspec
import numpy
from numpy.typing import NDArray

from rasm.rasters import arithmetic
from rasm.rasters.arithmetic import Elementwise, Namespace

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


class Part[V](msgspec.Struct, frozen=True, eq=False):
    """One of the surfaces.

    - `area`: Share of the point it covers
    - `terms`: What it states. One that states light alone gives it off and covers nothing
    """

    area: V
    terms: Mapping[str, V]


class Mixture[V: Elementwise, B](msgspec.Struct, frozen=True):
    """What surfaces are mixed in: lanes of texels, or a graph.

    - `functions`: Elementwise functions under their Array API names
    - `lanes`: Takes a value apart into its lanes
    - `constant`: Puts numbers beside each other as one value that is the same everywhere
    - `mean`: Mean of a weight over the whole surface, as far as it is known
    """

    functions: Namespace[V, B]
    lanes: Callable[[V], tuple[V, ...]]
    constant: Callable[[tuple[float, ...]], V]
    mean: Callable[[V], V]

    def averaged(self, weights: Iterable[V], values: tuple[V, ...], /) -> V:
        """Mean by weight. A point where nothing weighs takes what weighs elsewhere, so samples between two texels keep their color."""
        if all(value is values[0] for value in values):
            return values[0]
        held = tuple(weight + (self.mean(weight) * _TINY**2 + _TINY**3) for weight in weights)
        return _sum(map(mul, held, values)) / _sum(held)

    def joined(self, parts: tuple[Part[V], ...], /) -> dict[str, V]:
        """Joins what shares a point into one surface.

        Parts side by side divide it by area, and what none of them covers is black. Parts laid over one
        another add up to more than the whole, so each takes the share of it that its light needs. A metal
        and a body keep a color each, and highlights of unlike width stay two, the wider one as the haze.

        Returns:
            Terms by name. A metal has `conductor_color` and `edge_tint` of its own, and a second highlight
            takes `haze_share` of the light in its strongest band, `haze` of that in each. `anisotropy` holds
            the moment of the slopes of a highlight, y up.
        """
        ns, usual = self.functions, {name: self.constant(lanes) for name, lanes in TERMS.items()}
        none = self.constant((0.0,))
        bodies = tuple(part for part in parts if part.terms.keys() - LIGHT) or (Part(none, {"base_weight": none, "specular_weight": none}),)

        def held(name: str, among: tuple[Part[V], ...] = bodies, /) -> tuple[V, ...]:
            return tuple(part.terms.get(name, usual[name]) for part in among)

        def times(*rows: Iterable[V]) -> tuple[V, ...]:
            return tuple(reduce(mul, row) for row in zip(*rows, strict=True))

        def divided(whole: tuple[V, ...], share: tuple[V, ...], /) -> tuple[tuple[V, ...], tuple[V, ...]]:
            return times(whole, share), tuple(weight * (1.0 - part) for weight, part in zip(whole, share, strict=True))

        def over(weights: tuple[V, ...], *names: str) -> dict[str, V]:
            return {name: self.averaged(weights, held(name)) for name in names}

        metal, through, below, covering = (tuple(map(self._unit, held(name))) for name in ("base_metalness", "transmission_weight", "subsurface_weight", "geometry_opacity"))
        shown, shine, ior = times(held("base_weight"), held("base_color")), held("specular_weight"), held("specular_ior")
        areas = tuple(part.area for part in bodies)
        solid, bare = divided(areas, covering)

        ores, clays = divided(tuple(none + 1.0 for _ in bodies), metal)
        faces = tuple(self._unit(weight * _facing(index)) for weight, index in zip(shine, ior, strict=True))
        mirrored = tuple(map(add, times(ores, shown, held("conductor_weight")), times(clays, faces, held("specular_color"))))
        inner, outer = divided(clays, through)
        fleshes, mattes = divided(outer, below)
        sent = tuple(map(_sum, zip(mirrored, times(inner, held("transmission_color")), times(fleshes, held("subsurface_color")), times(mattes, shown), strict=True)))
        opacity = self._unit(ns.maximum(1.0 - _sum(bare), self._most(_sum(times(solid, sent)))))

        whole = tuple(share / ns.maximum(opacity, _TINY) for share in solid)
        light = times(whole, map(self._most, sent))
        total, needed = _sum(whole), _sum(light)
        crowded = ns.logical_and(ns.greater(total, 1.0 + 1e-3), ns.greater(needed, _TINY))
        share = tuple(ns.where(crowded, given / ns.maximum(needed, _TINY), area / ns.maximum(total, _TINY)) for area, given in zip(whole, light, strict=True))
        gain = tuple(ns.where(ns.greater(part, _TINY), area / ns.maximum(part, _TINY), 1.0) for area, part in zip(whole, share, strict=True))

        ore, clay = divided(share, metal)
        clearing, opaque = divided(clay, through)
        fleshy, matte = divided(opaque, below)
        reflecting = tuple(weight * (level + _TINY) for weight, level in zip(clay, times(gain, shine), strict=True))
        strength, index = self.averaged(clay, times(gain, shine)), self.averaged(reflecting, ior)
        root = ns.sqrt(ns.minimum(strength * _facing(index), 0.8))
        core, broad, (haze, haze_share) = self._highlights(times(whole, mirrored), *self._moments(held("specular_roughness"), held("stretch")))
        coated, dusted, filmed = (times(whole, held(name)) for name in ("coat_weight", "fuzz_weight", "thin_film_weight"))
        varnish = self._seen_as_one(coated, *self._moments(held("coat_roughness"), held("coat_stretch")))
        given = parts or bodies
        glow = _sum(times((part.area for part in given), *(held(name, given) for name in ("geometry_opacity", "emission_luminance", "emission_color"))))
        glow_color, luminance = self._apart(glow / ns.maximum(opacity, _TINY))
        return {
            "geometry_opacity": opacity,
            "base_color": self.averaged(times(matte, held("base_weight")), held("base_color")),
            "base_weight": ns.minimum(self.averaged(matte, times(gain, held("base_weight"))), 1.0),
            "conductor_color": self.averaged(ore, times(gain, shown)),
            "base_metalness": _sum(ore),
            "edge_tint": self.averaged(ore, held("specular_color")),
            "specular_color": self.averaged(reflecting, held("specular_color")),
            "specular_weight": ns.minimum(strength, 1.0),
            "specular_ior": ns.where(ns.greater(strength, 1.0), (1.0 + root) / (1.0 - root), index),
            "specular_roughness": core[0],
            "anisotropy": core[1],
            "haze": haze,
            "haze_share": haze_share,
            "haze_roughness": broad[0],
            "haze_anisotropy": broad[1],
            "transmission_color": ns.minimum(self.averaged(clearing, times(gain, held("transmission_color"))), 1.0),
            "transmission_weight": self.averaged(clay, through),
            "subsurface_color": ns.minimum(self.averaged(fleshy, times(gain, held("subsurface_color"))), 1.0),
            "subsurface_weight": self.averaged(opaque, below),
            "coat_roughness": varnish[0],
            "coat_anisotropy": varnish[1],
            **{name: ns.minimum(_sum(weights), 1.0) for name, weights in (("coat_weight", coated), ("fuzz_weight", dusted), ("thin_film_weight", filmed))},
            "emission_color": glow_color,
            "emission_luminance": luminance,
            **over(share, "geometry_normal"),
            **over(ore, "conductor_weight"),
            **over(clay, "geometry_thin_walled"),
            **over(opaque, "base_diffuse_roughness"),
            **over(clearing, "transmission_depth", "transmission_scatter", "transmission_scatter_anisotropy", "dispersion"),
            **over(fleshy, "subsurface_reach", "subsurface_scatter_anisotropy"),
            **over(coated, "coat_color", "coat_ior", "coat_darkening", "geometry_coat_normal"),
            **over(dusted, "fuzz_color", "fuzz_roughness"),
            **over(filmed, "thin_film_thickness", "thin_film_ior"),
        }

    # --- [LANES]

    def _unit(self, value: V, /) -> V:
        return self.functions.minimum(self.functions.maximum(value, 0.0), 1.0)

    def _most(self, color: V, /) -> V:
        """Brightest band of a color."""
        return reduce(self.functions.maximum, self.lanes(color))

    def _apart(self, color: V, /) -> tuple[V, V]:
        """Takes the brightest band out of a color, white where there is no light."""
        most = self._most(color)
        return self.functions.where(self.functions.greater(most, _TINY), color / self.functions.maximum(most, _TINY), 1.0), most

    # --- [HIGHLIGHTS]

    def _moments(self, roughness: tuple[V, ...], stretch: tuple[V, ...], /) -> tuple[tuple[V, ...], tuple[V, ...]]:
        """Mean square of the two widths of each highlight, and the moment of its slopes, both of which add up."""

        def leaning(way: V, /) -> V:
            amount = self.functions.minimum(self.functions.sqrt(_sum(map(_square, self.lanes(way)))), 0.999)
            narrow = _square(1.0 - amount)
            return way * ((1.0 - narrow) / (1.0 + narrow) / self.functions.maximum(amount, _TINY))

        return tuple(_square(_square(self._unit(width))) for width in roughness), tuple(map(leaning, stretch))

    def _seen_as_one(self, weights: tuple[V, ...], power: tuple[V, ...], moment: tuple[V, ...], /) -> tuple[V, V]:
        """Roughness and moment of highlights nobody tells apart."""
        mean = self.averaged(weights, power)
        return self.functions.sqrt(self.functions.sqrt(self.functions.minimum(mean, 1.0))), self.averaged(tuple(map(mul, weights, power)), moment)

    def _highlights(self, light: tuple[V, ...], power: tuple[V, ...], moment: tuple[V, ...], /) -> tuple[tuple[V, V], tuple[V, V], tuple[V, V]]:
        """Divides highlights into a narrow and a wide group where their widths fall apart most, by the light of each band.

        Returns:
            Roughness and moment of both groups, the same where one highlight is all there is to see, and the color and share of the light the wide one takes.
        """
        ns = self.functions
        weight, width = tuple(_sum(bands) * (1.0 / len(bands)) for bands in map(self.lanes, light)), tuple(map(ns.sqrt, power))
        seen, spread = _sum(weight), _sum(map(mul, weight, width))

        def kept(values: tuple[V, ...], border: V, /) -> tuple[V, ...]:
            return tuple(ns.where(ns.less_equal(wide, border), value, 0.0) for value, wide in zip(values, width, strict=True))

        def apart(border: V, /) -> V:
            """How far the highlights up to a width lie from the wider ones."""
            near = kept(weight, border)
            count, first = _sum(near), _sum(map(mul, near, width))
            return _square(first) / ns.maximum(count, _TINY) + _square(spread - first) / ns.maximum(seen - count, _TINY)

        def farther(best: tuple[V, V], row: tuple[V, V], /) -> tuple[V, V]:
            found = ns.greater(row[0], best[0])
            return ns.where(found, row[0], best[0]), ns.where(found, row[1], best[1])

        _, border = reduce(farther, zip(map(apart, width), width, strict=True))
        near = kept(weight, border)
        one, core, broad = (self._seen_as_one(held, power, moment) for held in (weight, near, tuple(held - close for held, close in zip(weight, near, strict=True))))
        bands = _sum(light)
        taken = (bands - _sum(kept(light, border))) / ns.maximum(bands, _TINY)
        color, share = self._apart(taken)
        unlike = ns.logical_and(ns.greater_equal(broad[0] - core[0], 0.02), ns.greater_equal(share, 1.0 / 256.0))
        parted = ns.logical_and(unlike, ns.less_equal(reduce(ns.minimum, self.lanes(taken)), 255.0 / 256.0))
        groups = tuple(tuple(starmap(lambda whole, part: ns.where(parted, part, whole), zip(one, group, strict=True))) for group in (core, broad))
        return (groups[0][0], groups[0][1]), (groups[1][0], groups[1][1]), (ns.where(parted, color, 1.0), ns.where(parted, share, 0.0))


# --- [OPERATIONS] -----------------------------------------------------------------------


def _sum[V: Elementwise](values: Iterable[V], /) -> V:
    return reduce(add, values)


def _square[V: Elementwise](value: V, /) -> V:
    return value * value


def _facing[V: Elementwise](index: V, /) -> V:
    """Share of the light a dielectric reflects head-on."""
    return _square((index - 1.0) / (index + 1.0))


# --- [COMPOSITION] ----------------------------------------------------------------------

TEXELS: Final = Mixture[NDArray[numpy.float64], NDArray[numpy.bool]](
    functions=arithmetic.ARRAYS,
    lanes=lambda plane: tuple(plane[..., lane : lane + 1] for lane in range(plane.shape[-1])),
    constant=lambda lanes: numpy.array([[lanes]], numpy.float64),
    mean=lambda weight: weight.mean(axis=(0, 1), keepdims=True),
)
"""Mixes planes of `(rows, columns, lanes)`, one texel standing for all where a value is the same everywhere."""

# --- [EXPORTS] --------------------------------------------------------------------------

__all__ = ()
